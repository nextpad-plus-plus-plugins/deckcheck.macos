// Plugin.mm — Entry.cs + Plugin.cs + Painter.cs: the plugin contract, menu
// commands and notifications, wired to the engine runner and the panel; and
// the squiggle painter. Everything runs on the UI thread; engine results come
// back via the main queue (spec §5). Every entry point catches everything:
// a plugin failure must never take Nextpad++ down (do no harm).

#import <Cocoa/Cocoa.h>

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#include "Deckcheck.h"

#include <algorithm>
#include <climits>
#include <set>
#include <unordered_map>

#define PLUGIN_NAME "deckcheck"
#ifndef DECKCHECK_VERSION
#define DECKCHECK_VERSION "0.0.0"
#endif

NppData nppData;
static const int NB_FUNC = 6;
static FuncItem funcItem[NB_FUNC];
static ShortcutKey checkShortcut;
// FuncItem indices (Entry.cs: ItemCheck..ItemAbout).
enum { ItemCheck = 0, ItemShow = 1, ItemMainDecks = 2, ItemDisable = 4, ItemAbout = 5 };

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
static intptr_t sci(uintptr_t handle, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(handle, msg, w, l);
}

static uintptr_t currentScintilla() {
    int which = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return which == 0 ? nppData._scintillaMainHandle : nppData._scintillaSecondHandle;
}

static std::string currentPath() {
    char buf[4096] = {0};
    npp(NPPM_GETFULLCURRENTPATH, sizeof(buf), (intptr_t)buf);
    return buf;
}

static std::string pathOfBuffer(uintptr_t bufferId) {
    char buf[4096] = {0};
    intptr_t len = npp(NPPM_GETFULLPATHFROMBUFFERID, bufferId, (intptr_t)buf);
    return len > 0 ? std::string(buf) : std::string();
}

// Case-insensitive path identity (APFS default), like the C# OrdinalIgnoreCase
// sets — via realpath, because the same file arrives both as /tmp/... (NSString
// path standardization strips /private) and /private/tmp/... (the host).
// Memoized: a model has few distinct files, findings can number tens of thousands.
static std::string pathKey(const std::string &p) {
    static std::unordered_map<std::string, std::string> cache;
    auto hit = cache.find(p);
    if (hit != cache.end()) return hit->second;
    char resolved[PATH_MAX];
    const char *use = realpath(p.c_str(), resolved) ? resolved : p.c_str();
    NSString *s = [NSString stringWithUTF8String:use];
    std::string key = [[s.precomposedStringWithCanonicalMapping lowercaseString] UTF8String];
    cache[p] = key;
    return key;
}

// Optional trace for debugging and the port's own tests: set the environment
// variable DECKCHECK_NPP_TRACE to a file path to append one line per event.
static void trace(NSString *fmt, ...) {
    static NSString *path = ^NSString * {
        const char *p = getenv("DECKCHECK_NPP_TRACE");
        return p && *p ? [NSString stringWithUTF8String:p] : nil;
    }();
    if (!path) return;
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        h = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!h) return;
    [h seekToEndOfFile];
    [h writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

// ── Painter.cs ─────────────────────────────────────────────────────────────

struct DCPaintedRange {
    intptr_t start, end;
    DCFinding finding;
};

static const int kPaintCap = 2000;  // spec §5: tens of thousands of findings must not freeze scrolling
static int sIndError = 9, sIndWarning = 10;  // fallback inside the plugin indicator range
static std::vector<DCPaintedRange> sRanges;
static std::unordered_map<std::string, std::vector<DCFinding>> sPainted;  // by pathKey

// A buffer is painted once per result, then its indicators move with edits;
// repainting from the result's line numbers after an edit would put squiggles
// on the wrong fields.
static std::set<std::string> sPaintMemo;  // pathKeys painted for sResultGen
static int sPaintMemoGen = -1;

static bool paintMemoTake(const std::string &path, int gen) {
    if (gen != sPaintMemoGen) { sPaintMemo.clear(); sPaintMemoGen = gen; }
    return sPaintMemo.insert(pathKey(path)).second;
}

static void painterAllocate() {
    int start = 0;
    if (npp(NPPM_ALLOCATEINDICATOR, 2, (intptr_t)&start) && start > 0) {
        sIndError = start;
        sIndWarning = start + 1;
    }
}

// Styles are (re)applied at paint time: this host has one Scintilla per tab
// behind each view handle, so a one-time setup would miss every later tab.
static void painterApplyStyles(uintptr_t v) {
    sci(v, SCI_INDICSETSTYLE, sIndError, INDIC_SQUIGGLEPIXMAP);
    sci(v, SCI_INDICSETFORE, sIndError, 0x0014E5);    // #E51400 as Scintilla's BGR
    sci(v, SCI_INDICSETSTYLE, sIndWarning, INDIC_SQUIGGLEPIXMAP);
    sci(v, SCI_INDICSETFORE, sIndWarning, 0x009BD7);  // #D79B00
}

static void painterClear(uintptr_t v) {
    intptr_t len = sci(v, SCI_GETLENGTH);
    for (int ind : {sIndError, sIndWarning}) {
        sci(v, SCI_SETINDICATORCURRENT, ind);
        sci(v, SCI_INDICATORCLEARRANGE, 0, len);
    }
    sRanges.clear();
}

// The line's bytes without its line ending.
static std::string lineBytes(uintptr_t v, intptr_t line) {
    intptr_t n = sci(v, SCI_LINELENGTH, line);
    if (n <= 0) return "";
    std::string b((size_t)n + 1, '\0');
    sci(v, SCI_GETLINE, line, (intptr_t)b.data());
    b.resize(n);
    while (!b.empty() && (b.back() == '\n' || b.back() == '\r')) b.pop_back();
    return b;
}

// The buffer range of a finding's field, clamped to its line.
static bool rangeOf(uintptr_t v, int encoding, const DCFinding &f, DCPaintedRange *out) {
    intptr_t line = f.line - 1;
    if (line < 0 || line >= sci(v, SCI_GETLINECOUNT)) return false;
    std::string text = lineBytes(v, line);
    int cp = (int)sci(v, SCI_GETCODEPAGE);
    int s = dcColumnToBuffer(f.line, f.column, encoding, cp, text);
    int e = dcColumnToBuffer(f.line, f.endColumn, encoding, cp, text);
    if (s < 0 || e < 0) return false;
    if (e <= s) e = std::min(s + 1, (int)text.size());
    if (e <= s) return false;
    intptr_t start = sci(v, SCI_POSITIONFROMLINE, line);
    out->start = start + s;
    out->end = start + e;
    out->finding = f;
    return true;
}

static int currentBufferEncoding() {
    uintptr_t buffer = (uintptr_t)npp(NPPM_GETCURRENTBUFFERID);
    // Returns the Windows UniMode. Hosts that don't dispatch this yet return
    // 0 (= ANSI), which is byte-exact for the ASCII decks LS-DYNA uses.
    return (int)npp(NPPM_GETBUFFERENCODING, buffer, 0);
}

// Each filled range carries the value (index + 1) of its finding, so a hover
// finds the finding from the indicator itself: the ranges move with edits,
// the positions captured here do not.
static int painterPaint(uintptr_t v, const std::string &path, int encoding,
                        const std::vector<DCFinding> &mine) {
    painterApplyStyles(v);
    painterClear(v);
    std::vector<DCFinding> painted;
    for (const DCFinding &f : mine) {
        DCPaintedRange r;
        if (!rangeOf(v, encoding, f, &r)) continue;
        painted.push_back(f);
        sci(v, SCI_SETINDICATORCURRENT, f.severity == "error" ? sIndError : sIndWarning);
        sci(v, SCI_SETINDICATORVALUE, (uptr_t)painted.size());
        sci(v, SCI_INDICATORFILLRANGE, r.start, r.end - r.start);
        sRanges.push_back(r);
    }
    sPainted[pathKey(path)] = std::move(painted);
    return (int)sRanges.size();
}

static const DCFinding *findingAt(uintptr_t v, const std::string &path, intptr_t pos) {
    auto it = sPainted.find(pathKey(path));
    if (it == sPainted.end()) return nullptr;
    for (int ind : {sIndError, sIndWarning}) {
        int val = (int)sci(v, SCI_INDICATORVALUEAT, ind, pos);
        if (val > 0 && val <= (int)it->second.size()) return &it->second[val - 1];
    }
    return nullptr;
}

// ── Plugin.cs state ────────────────────────────────────────────────────────

static const char *kDeckSuffixes[] = {".k", ".key", ".dyn", ".inc"};

static DCPanelView *sPanelView = nil;
static bool sPanelRegistered = false;
static DCEngineRun *sRun = nullptr;
static int sGen = 0;
static std::set<std::string> sReached;   // pathKeys of the last checked models
static std::set<std::string> sUnsaved;   // pathKeys; values keep original case separately
static std::unordered_map<std::string, std::string> sUnsavedNames;  // pathKey → path
static bool sHaveResult = false;
static DCResult sLastResult;
static std::string sLastFolder;
static int sResultGen = 0;
static bool sFailedOnce = false;
static bool sCalltipShown = false;

static void jumpTo(const DCFinding &f);
static void paintActive();

static void fail(NSException *e) {
    trace(@"internal_error %@", e.reason);
    if (sFailedOnce) return;  // reported once, then deckcheck steps aside (spec §5)
    sFailedOnce = true;
    @try {
        if (sPanelView)
            [sPanelView showMessage:[NSString stringWithFormat:
                @"deckcheck: internal error: %@ (please report this)", e.reason]];
    } @catch (NSException *) { }
}

static DCPanelView *thePanel() {
    if (!sPanelView) {
        sPanelView = [DCPanelView new];
        sPanelView.onJump = ^(const DCFinding &f) {
            @try { jumpTo(f); } @catch (NSException *e) { fail(e); }
        };
    }
    return sPanelView;
}

static void showPanel() {
    DCPanelView *p = thePanel();
    if (!sPanelRegistered) {
        tTbData d = {};
        d.hClient = (__bridge void *)p;
        d.pszName = PLUGIN_NAME;
        d.dlgID = ItemShow;  // a plain open command, as session restore requires
        d.uMask = DWS_DF_CONT_BOTTOM;
        d.pszModuleName = PLUGIN_NAME;
        d.pszAddInfo = "";
        sPanelRegistered = npp(NPPM_DMMREGASDCKDLG, 0, (intptr_t)&d) != 0;
    }
    if (sPanelRegistered)
        npp(NPPM_DMMSHOW, 0, (intptr_t)(__bridge void *)p);
    trace(@"panel_shown");
}

static bool inModel(const std::string &path) {
    return sReached.count(pathKey(path)) != 0;
}

// Save checks a deck, or any file the last checked model reached; a note
// beside the model starts nothing.
static bool checksOnSave(const std::string &path) {
    NSString *ext = [NSString stringWithUTF8String:path.c_str()].pathExtension.lowercaseString;
    for (const char *s : kDeckSuffixes)
        if ([ext isEqualToString:[NSString stringWithUTF8String:s + 1]]) return true;
    return inModel(path);
}

static void cancelRun() {
    if (sRun) { sRun->cancel(); sRun = nullptr; }
    sGen++;
}

static void done(int gen, const std::string &path, const DCRunOutcome &o) {
    if (gen != sGen) return;  // a newer check started: this result must never reach the panel
    sRun = nullptr;
    if (o.cancelled) { trace(@"check_cancelled %s", path.c_str()); return; }
    NSString *file = [NSString stringWithUTF8String:path.c_str()];
    if (!o.ok) {
        [thePanel() showMessage:[NSString stringWithFormat:@"deckcheck could not check %@: %s",
                                 file.lastPathComponent, o.error.c_str()]];
        trace(@"check_error %s: %s", path.c_str(), o.error.c_str());
        return;
    }
    sLastFolder = o.folder;
    sLastResult = o.result;
    sHaveResult = true;
    sResultGen++;
    sReached.clear();
    sReached.insert(pathKey(path));
    for (const DCModel &m : o.result.models)
        for (const std::string &f : m.reachedPaths) sReached.insert(pathKey(f));
    std::vector<std::string> unsaved;
    for (const auto &kv : sUnsavedNames)
        if (sReached.count(kv.first)) unsaved.push_back(kv.second);
    std::sort(unsaved.begin(), unsaved.end());
    [thePanel() showResult:o.result seconds:o.seconds file:file unsaved:unsaved];
    trace(@"check_done %s: %d errors %d warnings %zu rows %.1fs", path.c_str(),
          o.result.errors, o.result.warnings, o.result.diagnostics.size(), o.seconds);
    paintActive();
}

static void check(const std::string &path, bool requested) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (path.empty() || path[0] != '/' ||
        ![fm fileExistsAtPath:[NSString stringWithUTF8String:path.c_str()]]) {
        if (requested) {
            showPanel();
            [thePanel() showMessage:@"Save the file first: deckcheck checks files as they are on disk."];
        }
        return;
    }
    std::string engine = dcFindEngine();
    if (engine.empty()) {
        showPanel();
        std::string override_ = dcSettingsEngineOverride();
        NSString *msg = !override_.empty()
            ? [NSString stringWithFormat:@"deckcheck engine not found: the \"engine\" path in "
               @"settings.json (%s) does not exist or is not executable.", override_.c_str()]
            : @"deckcheck engine not found. Install it with “pip3 install deckcheck” "
              @"(needs Python 3.11 or newer, e.g. from python.org or Homebrew), "
              @"then run Check model again.";
        [thePanel() showMessage:msg];
        trace(@"engine_missing");
        return;
    }
    cancelRun();
    int gen = ++sGen;
    if (requested) showPanel();  // a save updates the panel but never forces it open
    [thePanel() showRunning:[NSString stringWithUTF8String:path.c_str()]];
    trace(@"check_started %s (engine %s)", path.c_str(), engine.c_str());
    std::string folder = [NSString stringWithUTF8String:path.c_str()]
                             .stringByDeletingLastPathComponent.UTF8String;
    sRun = DCEngineRun::start(engine, path, dcMainDecksFor(folder),
                              [gen, path](const DCRunOutcome &o) {
        @try { done(gen, path, o); } @catch (NSException *e) { fail(e); }
    });
}

// ── squiggles in the active document (spec §4); none while disabled ────────

static void paintActive() {
    std::string path = currentPath();
    if (path.empty()) return;
    uintptr_t v = currentScintilla();
    if (dcSettingsDisabled()) {
        painterClear(v);  // a tab painted before Disable is cleared when it becomes active
        trace(@"painted %s: cleared (disabled)", path.c_str());
        return;
    }
    if (!sHaveResult || !paintMemoTake(path, sResultGen)) return;
    std::string want = pathKey(path);
    std::vector<DCFinding> mine;
    for (const DCFinding &f : sLastResult.diagnostics)
        if (pathKey(f.path.empty() ? f.file : f.path) == want) mine.push_back(f);
    std::sort(mine.begin(), mine.end(), [](const DCFinding &a, const DCFinding &b) {
        return a.line != b.line ? a.line < b.line : a.column < b.column;
    });
    if ((int)mine.size() > kPaintCap) mine.resize(kPaintCap);
    int n = painterPaint(v, path, currentBufferEncoding(), mine);
    trace(@"painted %s: %d", path.c_str(), n);
}

// ── hover calltip ──────────────────────────────────────────────────────────

static void showCalltip(uintptr_t v, intptr_t pos) {
    const DCFinding *hit = findingAt(v, currentPath(), pos);
    if (!hit) return;
    std::string text = hit->code + " " + hit->severity + ": " + hit->message;
    sci(v, SCI_CALLTIPSHOW, pos, (intptr_t)text.c_str());
    sCalltipShown = true;
    trace(@"calltip %s", text.c_str());
}

// ── jump (panel double-click) ──────────────────────────────────────────────

static void jumpTo(const DCFinding &f) {
    std::string file = !f.path.empty() ? f.path
        : std::string([[NSString stringWithUTF8String:sLastFolder.c_str()]
                       stringByAppendingPathComponent:
                       [NSString stringWithUTF8String:f.file.c_str()]].UTF8String);
    npp(NPPM_DOOPEN, 0, (intptr_t)file.c_str());
    uintptr_t v = currentScintilla();
    intptr_t line = std::max(f.line - 1, 0);
    sci(v, SCI_GOTOLINE, line);
    DCPaintedRange r;
    if (rangeOf(v, currentBufferEncoding(), f, &r))
        sci(v, SCI_SETSEL, r.start, r.end);
    sci(v, SCI_SCROLLCARET);
    sci(v, SCI_GRABFOCUS);
    trace(@"jumped %s:%d", file.c_str(), f.line);
}

// ── menu commands ──────────────────────────────────────────────────────────

static void checkCurrent() {
    if (dcSettingsDisabled()) {
        showPanel();
        [thePanel() showMessage:@"deckcheck is disabled. Plugins > deckcheck > Disable turns it back on."];
        return;
    }
    check(currentPath(), true);
}

static void editMainDecks() {
    std::string path = currentPath();
    if (path.empty() || path[0] != '/') {
        NSAlert *a = [NSAlert new];
        a.messageText = @"deckcheck";
        a.informativeText = @"Save the file first: main decks are set per folder.";
        [a runModal];
        return;
    }
    NSString *folder = [NSString stringWithUTF8String:path.c_str()]
                           .stringByDeletingLastPathComponent;
    std::vector<std::string> decks;
    if (!dcRunMainDecksDialog(folder, dcMainDecksFor(folder.UTF8String), &decks)) return;
    dcSetMainDecks(folder.UTF8String, decks);
    dcSettingsSave();
    trace(@"main_decks %s: %zu", folder.UTF8String, decks.size());
}

static void toggleDisabled() {
    dcSettingsSetDisabled(!dcSettingsDisabled());
    dcSettingsSave();
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[ItemDisable]._cmdID,
        dcSettingsDisabled() ? 1 : 0);
    sPaintMemo.clear();
    sPaintMemoGen = -1;
    if (dcSettingsDisabled()) {
        cancelRun();
        // Both split views; other tabs are cleared on activation.
        for (uintptr_t v : {nppData._scintillaMainHandle, nppData._scintillaSecondHandle})
            painterClear(v);
        if (sPanelView)
            [sPanelView showMessage:@"deckcheck is disabled. Plugins > deckcheck > Disable turns it back on."];
    } else {
        paintActive();
    }
    trace(@"disabled %d", dcSettingsDisabled());
}

static void about() {
    NSAlert *a = [NSAlert new];
    a.messageText = @"About deckcheck";
    a.informativeText = @"deckcheck " DECKCHECK_VERSION "\n"
        @"Checks LS-DYNA keyword decks for structural mistakes.\n"
        @"Engine: install with “pip3 install deckcheck” (Python 3.11+).\n"
        @"https://github.com/chintan-dshel/deckcheck";
    [a runModal];
}

#define SAFE(body) @try { body; } @catch (NSException *e) { fail(e); }

static void cmdCheck()     { SAFE(checkCurrent()) }
static void cmdShow()      { SAFE(showPanel()) }
static void cmdMainDecks() { SAFE(editMainDecks()) }
static void cmdDisable()   { SAFE(toggleDisabled()) }
static void cmdAbout()     { SAFE(about()) }

// ── notifications ──────────────────────────────────────────────────────────

static const int kDwellMs = 500, kDwellForever = 10000000;  // SC_TIME_FOREVER

// Per-tab Scintillas: the dwell time must be (re)applied as tabs activate,
// never stomping a value some other plugin or the host already set.
static void applyDwellTime(uintptr_t v) {
    if (sci(v, SCI_GETMOUSEDWELLTIME) >= kDwellForever)
        sci(v, SCI_SETMOUSEDWELLTIME, kDwellMs);
}

static void onNotify(SCNotification *n) {
    switch (n->nmhdr.code) {
        case NPPN_READY:
            npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[ItemDisable]._cmdID,
                dcSettingsDisabled() ? 1 : 0);
            painterAllocate();
            for (uintptr_t v : {nppData._scintillaMainHandle, nppData._scintillaSecondHandle})
                applyDwellTime(v);
            break;

        case NPPN_BUFFERACTIVATED:
            applyDwellTime(currentScintilla());
            paintActive();
            break;

        case SCN_DWELLSTART:
            showCalltip(currentScintilla(), (intptr_t)n->position);
            break;

        case SCN_DWELLEND:
            if (sCalltipShown) {
                sci(currentScintilla(), SCI_CALLTIPCANCEL);
                sCalltipShown = false;
            }
            break;

        case NPPN_FILESAVED: {
            std::string path = pathOfBuffer((uintptr_t)n->nmhdr.idFrom);
            if (path.empty()) break;
            sUnsaved.erase(pathKey(path));
            sUnsavedNames.erase(pathKey(path));
            if (!dcSettingsDisabled() && checksOnSave(path)) check(path, false);
            break;
        }

        case NPPN_SHUTDOWN:
            cancelRun();
            break;

        case SCN_SAVEPOINTLEFT:
        case SCN_SAVEPOINTREACHED: {
            std::string path = currentPath();
            if (path.empty()) break;
            if (n->nmhdr.code == SCN_SAVEPOINTLEFT) {
                sUnsaved.insert(pathKey(path));
                sUnsavedNames[pathKey(path)] = path;
                if (sPanelView && inModel(path)) [sPanelView markEdited];
            } else {
                sUnsaved.erase(pathKey(path));
                sUnsavedNames.erase(pathKey(path));
            }
            break;
        }
    }
}

// ── plugin contract ────────────────────────────────────────────────────────

extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;

    char configDir[4096] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(configDir), (intptr_t)configDir);
    NSString *root = configDir[0] ? [NSString stringWithUTF8String:configDir] : @"/tmp";
    dcSettingsSetPath([[root stringByAppendingPathComponent:@"deckcheck"]
                       stringByAppendingPathComponent:@"settings.json"].UTF8String);

    int idx = 0;
    auto addItem = [&](const char *name, PFUNCPLUGINCMD func, ShortcutKey *key = nullptr) {
        strlcpy(funcItem[idx]._itemName, name, NPP_MENU_ITEM_SIZE);
        funcItem[idx]._pFunc = func;
        funcItem[idx]._init2Check = false;
        funcItem[idx]._pShKey = key;
        idx++;
    };
    // Windows: Alt+Shift+K. This host only registers chords with Ctrl or Cmd,
    // so the nearest working analogue is ⌃⇧K.
    checkShortcut = {true, false, true, false, 'K'};

    addItem("Check model", cmdCheck, &checkShortcut);  // 0
    addItem("Show findings", cmdShow);                 // 1
    addItem("Main decks...", cmdMainDecks);            // 2
    addItem("", nullptr);                              // 3 ---
    addItem("Disable", cmdDisable);                    // 4
    addItem("About", cmdAbout);                        // 5
}

extern "C" NPP_EXPORT const char *getName() {
    return PLUGIN_NAME;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    SAFE(onNotify(n))
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

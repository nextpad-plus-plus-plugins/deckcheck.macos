// deckcheck.macos — macOS port of the deckcheck Notepad++ plugin
// (upstream https://github.com/chintan-dshel/deckcheck, editors/notepadpp,
// Apache-2.0). Checks LS-DYNA keyword decks for structural mistakes across
// the whole model and its includes; findings appear as squiggles and in a
// docked findings panel.
//
// The Windows plugin bundles a PyInstaller-frozen engine; this port discovers
// a user-installed engine instead (`pip install deckcheck`, Python 3.11+) —
// see EngineRun.mm for the search order.
//
// Deckcheck.h — shared types and cross-file functions. The C++ types mirror
// the C# shim's Findings.cs one to one.

#ifndef DECKCHECK_H
#define DECKCHECK_H

#include <string>
#include <vector>
#include <functional>

#ifdef __OBJC__
#import <Cocoa/Cocoa.h>
#endif

struct NppData;  // NppPluginInterfaceMac.h

// ── Findings.cs ────────────────────────────────────────────────────────────

struct DCModel {
    std::string main;
    int files = 0;
    bool alone = false;
    std::vector<std::string> reached;       // as the engine prints them (relative)
    std::vector<std::string> reachedPaths;  // absolute, resolved off the UI thread
};

struct DCFinding {
    std::string file, severity, code, message;
    std::string path;  // absolute, resolved from the engine's working directory
    int line = 0, column = 0, endColumn = 0;
};

struct DCNotChecked {
    std::string main, what;
    std::vector<std::string> reasons;
    int count = 0;
};

struct DCResult {
    std::vector<DCModel> models;
    std::vector<DCFinding> diagnostics;
    std::vector<DCNotChecked> notChecked;
    int errors = 0, warnings = 0;
};

// Parses `deckcheck --format json` output ("version": 1). Returns false and
// sets *error when the JSON is invalid or from an unsupported engine.
bool dcParseFindings(const std::string &json, DCResult *out, std::string *error);

// ── PanelText.cs ───────────────────────────────────────────────────────────

std::string dcSummary(const DCResult &r, double seconds, const std::string &file);
// Note rows: unsaved-change warnings above the findings, "Not checked" below.
void dcNoteRows(const DCResult &r, const std::vector<std::string> &unsavedFiles,
                std::vector<std::string> *above, std::vector<std::string> *below);

// ── ColumnMap.cs ───────────────────────────────────────────────────────────
// The engine reports Latin-1 byte columns of the file on disk; Scintilla
// positions are bytes of the buffer. The buffer encoding is the host's
// UniMode (NPPM_GETBUFFERENCODING — returns 0 on hosts that don't dispatch
// it yet, which collapses every mapping to the ANSI one; identical for the
// ASCII decks LS-DYNA uses).

enum DCUniMode {
    DCAnsi = 0, DCUtf8Bom = 1, DCUtf16BE = 2, DCUtf16LE = 3,
    DCUtf8 = 4, DCSevenBit = 5, DCUtf16BENoBom = 6, DCUtf16LENoBom = 7,
};
const int kDCCodepageUtf8 = 65001;

// line and column are the engine's (1-based); the result is a 0-based byte
// offset into bufferLine, or -1 when there is no mapping (UTF-16 buffers).
int dcColumnToBuffer(int line, int column, int encoding, int codepage,
                     const std::string &bufferLine);

// ── Settings.cs ────────────────────────────────────────────────────────────
// <plugins config dir>/deckcheck/settings.json: {"disabled": bool,
// "folders": {"<abs folder>": ["main.k", ...]}, "engine": "<path>"}.
// A missing or corrupt file means defaults; settings never stop the host.

struct DCSettings;
DCSettings &dcSettings();                   // loads lazily on first use
void dcSettingsSetPath(const std::string &settingsJsonPath);
bool dcSettingsDisabled();
void dcSettingsSetDisabled(bool disabled);
std::string dcSettingsEngineOverride();     // "" when not set
std::vector<std::string> dcMainDecksFor(const std::string &folder);
void dcSetMainDecks(const std::string &folder, const std::vector<std::string> &decks);
void dcSettingsSave();

// ── EngineRun.cs ───────────────────────────────────────────────────────────

struct DCRunOutcome {
    DCResult result;
    bool ok = false;         // result is valid
    std::string error;       // set when !ok && !cancelled
    bool cancelled = false;
    double seconds = 0;
    std::string folder;      // engine cwd: relative paths resolve against it
};

// Finds the engine executable: settings "engine" override, then `deckcheck`
// on PATH and in the usual install locations. Returns "" when not found.
std::string dcFindEngine();

// One check, off the UI thread. `done` is called exactly once, on the main
// queue. Cancel() guarantees a stale run's result never reaches `done` as ok.
class DCEngineRun {
public:
    static DCEngineRun *start(const std::string &exe, const std::string &file,
                              const std::vector<std::string> &mainDecks,
                              std::function<void(const DCRunOutcome &)> done);
    void cancel();
private:
    DCEngineRun() {}
    void *_impl = nullptr;  // DCEngineRunImpl (ObjC), strong via bridge-retain
    friend class DCEngineRunImpl_Friend;
};

#ifdef __OBJC__

// ── Panel.cs ───────────────────────────────────────────────────────────────

// The docked findings panel's content view. Rows: unsaved-change notes, then
// the findings, then the "Not checked" notes.
@interface DCPanelView : NSView
@property(nonatomic, copy) void (^onJump)(const DCFinding &f);
- (void)showMessage:(NSString *)message;
- (void)showRunning:(NSString *)file;
- (void)showResult:(const DCResult &)r seconds:(double)seconds file:(NSString *)file
           unsaved:(const std::vector<std::string> &)unsaved;
- (void)markEdited;
@end

// Main decks dialog: returns YES and fills *decks when the user accepts.
bool dcRunMainDecksDialog(NSString *folder, const std::vector<std::string> &current,
                          std::vector<std::string> *decks);

#endif /* __OBJC__ */

#endif /* DECKCHECK_H */

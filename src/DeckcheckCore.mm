// DeckcheckCore.mm — pure logic ported from the C# shim: Findings.cs (JSON
// parse), PanelText.cs (panel wording), ColumnMap.cs (disk column → buffer
// byte), Settings.cs (settings.json). No UI, no host calls: unit-testable.

#import <Foundation/Foundation.h>
#include "Deckcheck.h"

#include <algorithm>
#include <map>

// ── Findings.cs ────────────────────────────────────────────────────────────

static const int kSupportedVersion = 1;

static std::string dcStr(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:[NSString class]] ? std::string([(NSString *)v UTF8String]) : std::string();
}

static int dcInt(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v respondsToSelector:@selector(intValue)] ? [v intValue] : 0;
}

bool dcParseFindings(const std::string &json, DCResult *out, std::string *error) {
    NSData *data = [NSData dataWithBytes:json.data() length:json.size()];
    NSDictionary *root = nil;
    @try {
        root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    } @catch (NSException *) { root = nil; }
    if (![root isKindOfClass:[NSDictionary class]]) {
        *error = "engine output is not valid JSON";
        return false;
    }
    int version = dcInt(root, @"version");
    if (version != kSupportedVersion) {
        *error = "unsupported engine output version " + std::to_string(version) +
                 " (this plugin reads version " + std::to_string(kSupportedVersion) + ")";
        return false;
    }
    if (!root[@"models"]) { *error = "engine too old: no models in its output"; return false; }
    DCResult r;
    for (NSDictionary *m in root[@"models"]) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        if (!m[@"reached"]) { *error = "engine too old: no reached files in its output"; return false; }
        DCModel model;
        model.main = dcStr(m, @"main");
        model.files = dcInt(m, @"files");
        model.alone = [m[@"alone"] boolValue];
        for (NSString *f in m[@"reached"])
            if ([f isKindOfClass:[NSString class]]) model.reached.push_back(f.UTF8String);
        r.models.push_back(std::move(model));
    }
    for (NSDictionary *d in root[@"diagnostics"]) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        DCFinding f;
        f.file = dcStr(d, @"file");
        f.line = dcInt(d, @"line");
        f.column = dcInt(d, @"column");
        f.endColumn = dcInt(d, @"end_column");
        f.severity = dcStr(d, @"severity");
        f.code = dcStr(d, @"code");
        f.message = dcStr(d, @"message");
        r.diagnostics.push_back(std::move(f));
    }
    for (NSDictionary *n in root[@"not_checked"]) {
        if (![n isKindOfClass:[NSDictionary class]]) continue;
        DCNotChecked nc;
        nc.main = dcStr(n, @"main");
        nc.what = dcStr(n, @"what");
        nc.count = dcInt(n, @"count");
        for (NSString *reason in n[@"reasons"])
            if ([reason isKindOfClass:[NSString class]]) nc.reasons.push_back(reason.UTF8String);
        r.notChecked.push_back(std::move(nc));
    }
    NSDictionary *summary = root[@"summary"];
    if ([summary isKindOfClass:[NSDictionary class]]) {
        r.errors = dcInt(summary, @"errors");
        r.warnings = dcInt(summary, @"warnings");
    }
    *out = std::move(r);
    return true;
}

// ── PanelText.cs ───────────────────────────────────────────────────────────

static std::string dcPlural(int n, const char *word) {
    return std::to_string(n) + " " + word + (n == 1 ? "" : "s");
}

static std::string dcFileName(const std::string &path) {
    size_t slash = path.find_last_of('/');
    return slash == std::string::npos ? path : path.substr(slash + 1);
}

std::string dcSummary(const DCResult &r, double seconds, const std::string &file) {
    char secs[32];
    snprintf(secs, sizeof(secs), "%.1f s", seconds);
    std::string counts = dcPlural(r.errors, "error") + ", " + dcPlural(r.warnings, "warning") + ", " + secs;
    if (r.models.size() == 1 && r.models[0].alone)
        return "Checked alone: no main deck in this folder includes " + dcFileName(file) +
               " (Plugins > deckcheck > Main decks...). " + counts;
    std::string mains;
    int files = 0;
    for (const DCModel &m : r.models) {
        if (!mains.empty()) mains += ", ";
        mains += m.main;
        files += m.files;
    }
    return mains + ": " + dcPlural(files, "file") + ", " + counts;
}

void dcNoteRows(const DCResult &r, const std::vector<std::string> &unsavedFiles,
                std::vector<std::string> *above, std::vector<std::string> *below) {
    above->clear();
    below->clear();
    for (const std::string &u : unsavedFiles)
        above->push_back("Unsaved changes in " + dcFileName(u) + " are not checked.");
    if (!r.notChecked.empty()) {
        below->push_back("Not checked:");
        for (const DCNotChecked &n : r.notChecked) {
            std::string reasons;
            for (const std::string &reason : n.reasons) {
                if (!reasons.empty()) reasons += "; ";
                reasons += reason;
            }
            std::string more = n.count > (int)n.reasons.size()
                               ? " (+" + std::to_string(n.count - (int)n.reasons.size()) + " more)" : "";
            below->push_back("  " + n.what + ": " + reasons + more);
        }
    }
}

// ── ColumnMap.cs ───────────────────────────────────────────────────────────

int dcColumnToBuffer(int line, int column, int encoding, int codepage,
                     const std::string &bufferLine) {
    if (encoding == DCUtf16BE || encoding == DCUtf16LE ||
        encoding == DCUtf16BENoBom || encoding == DCUtf16LENoBom)
        return -1;
    int disk = std::max(column - 1, 0);
    if (line == 1 && encoding == DCUtf8Bom) disk = std::max(disk - 3, 0);
    int offset = disk;
    if ((encoding == DCAnsi || encoding == DCSevenBit) && codepage == kDCCodepageUtf8) {
        // Each disk byte is one character; count the UTF-8 bytes of the first
        // `disk` characters of the buffer line.
        int chars = 0, bytes = 0;
        const unsigned char *p = (const unsigned char *)bufferLine.data();
        int n = (int)bufferLine.size();
        while (bytes < n && chars < disk) {
            unsigned char c = p[bytes];
            bytes += c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
            chars++;
        }
        offset = std::min(bytes, n);
    }
    return std::min(offset, (int)bufferLine.size());
}

// ── Settings.cs ────────────────────────────────────────────────────────────

struct DCSettings {
    std::string path;
    bool loaded = false;
    bool disabled = false;
    std::string engine;
    std::map<std::string, std::vector<std::string>> folders;
};

static DCSettings sSettings;

static std::string dcFolderKey(const std::string &folder) {
    NSString *s = [[NSString stringWithUTF8String:folder.c_str()] stringByStandardizingPath];
    s = [s.precomposedStringWithCanonicalMapping lowercaseString];
    while (s.length > 1 && [s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    return s.UTF8String;
}

void dcSettingsSetPath(const std::string &settingsJsonPath) {
    sSettings.path = settingsJsonPath;
}

static void dcSettingsLoad() {
    if (sSettings.loaded) return;
    sSettings.loaded = true;
    NSData *data = [NSData dataWithContentsOfFile:
                    [NSString stringWithUTF8String:sSettings.path.c_str()]];
    if (!data) return;
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return;
    if ([root[@"disabled"] isKindOfClass:[NSNumber class]])
        sSettings.disabled = [root[@"disabled"] boolValue];
    if ([root[@"engine"] isKindOfClass:[NSString class]])
        sSettings.engine = [(NSString *)root[@"engine"] UTF8String];
    NSDictionary *folders = root[@"folders"];
    if ([folders isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in folders) {
            NSArray *list = folders[key];
            if (![list isKindOfClass:[NSArray class]]) continue;
            std::vector<std::string> decks;
            for (NSString *d in list)
                if ([d isKindOfClass:[NSString class]]) decks.push_back(d.UTF8String);
            sSettings.folders[dcFolderKey(key.UTF8String)] = std::move(decks);
        }
    }
}

DCSettings &dcSettings() { dcSettingsLoad(); return sSettings; }
bool dcSettingsDisabled() { return dcSettings().disabled; }
void dcSettingsSetDisabled(bool disabled) { dcSettings().disabled = disabled; }
std::string dcSettingsEngineOverride() { return dcSettings().engine; }

std::vector<std::string> dcMainDecksFor(const std::string &folder) {
    DCSettings &s = dcSettings();
    auto it = s.folders.find(dcFolderKey(folder));
    return it == s.folders.end() ? std::vector<std::string>() : it->second;
}

void dcSetMainDecks(const std::string &folder, const std::vector<std::string> &decks) {
    std::vector<std::string> list;
    for (const std::string &d : decks) {
        NSString *trimmed = [[NSString stringWithUTF8String:d.c_str()]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length) list.push_back(trimmed.UTF8String);
    }
    DCSettings &s = dcSettings();
    if (list.empty()) s.folders.erase(dcFolderKey(folder));
    else s.folders[dcFolderKey(folder)] = std::move(list);
}

void dcSettingsSave() {
    DCSettings &s = dcSettings();
    NSMutableDictionary *folders = [NSMutableDictionary dictionary];
    for (const auto &kv : s.folders) {
        NSMutableArray *list = [NSMutableArray array];
        for (const std::string &d : kv.second)
            [list addObject:[NSString stringWithUTF8String:d.c_str()]];
        folders[[NSString stringWithUTF8String:kv.first.c_str()]] = list;
    }
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    root[@"disabled"] = @(s.disabled);
    root[@"folders"] = folders;
    if (!s.engine.empty()) root[@"engine"] = [NSString stringWithUTF8String:s.engine.c_str()];
    NSData *data = [NSJSONSerialization dataWithJSONObject:root
                    options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return;
    NSString *path = [NSString stringWithUTF8String:s.path.c_str()];
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [data writeToFile:path atomically:YES];
}

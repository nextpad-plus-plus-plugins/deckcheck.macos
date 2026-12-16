// core_test.mm — checks for the pure-logic layer (DeckcheckCore.mm), run on
// the build host: JSON parsing, panel wording, the column map, settings
// round-trip. Prints CHECK lines; exits nonzero on any failure.

#import <Foundation/Foundation.h>
#include "Deckcheck.h"
#include <cstdio>

static int passed = 0, failed = 0;

static void check(bool ok, const char *what) {
    printf("[%s] %s\n", ok ? "PASS" : "FAIL", what);
    (ok ? passed : failed)++;
}

static const char *kSampleJson = R"JSON({
  "version": 1,
  "models": [{"main": "main.k", "files": 2, "alone": false, "reached": ["main.k", "inc/mat.k"]}],
  "diagnostics": [
    {"file": "main.k", "line": 3, "column": 1, "end_column": 15, "severity": "error",
     "code": "DC004", "message": "include file 'missing.k' not found", "related": []},
    {"file": "inc/mat.k", "line": 7, "column": 9, "end_column": 11, "severity": "warning",
     "code": "DC006", "message": "no effect", "related": []}
  ],
  "not_checked": [{"main": "main.k", "what": "unused MAT (DC005)",
                   "reasons": ["missing include"], "count": 3}],
  "summary": {"errors": 1, "warnings": 1}
})JSON";

int main() {
    @autoreleasepool {
        // ── Findings parse ────────────────────────────────────────────────
        DCResult r;
        std::string err;
        check(dcParseFindings(kSampleJson, &r, &err), "sample JSON parses");
        check(r.models.size() == 1 && r.models[0].files == 2, "model fields");
        check(r.models[0].reached.size() == 2, "reached list");
        check(r.diagnostics.size() == 2 && r.diagnostics[0].code == "DC004" &&
              r.diagnostics[1].severity == "warning", "diagnostics fields");
        check(r.notChecked.size() == 1 && r.notChecked[0].count == 3, "not_checked fields");
        check(r.errors == 1 && r.warnings == 1, "summary counts");

        DCResult bad;
        check(!dcParseFindings("not json", &bad, &err) &&
              err == "engine output is not valid JSON", "invalid JSON rejected");
        check(!dcParseFindings("{\"version\": 2}", &bad, &err) &&
              err.find("unsupported engine output version 2") == 0, "future version rejected");
        check(!dcParseFindings("{\"version\": 1}", &bad, &err) &&
              err.find("engine too old") == 0, "missing models rejected");

        // ── PanelText ─────────────────────────────────────────────────────
        check(dcSummary(r, 1.26, "/x/main.k") ==
              "main.k: 2 files, 1 error, 1 warning, 1.3 s", "summary wording");
        DCResult alone = r;
        alone.models[0].alone = true;
        check(dcSummary(alone, 0.5, "/x/note.k").find("Checked alone: no main deck") == 0,
              "alone wording");
        std::vector<std::string> above, below;
        dcNoteRows(r, {"/x/a.k"}, &above, &below);
        check(above.size() == 1 && above[0] == "Unsaved changes in a.k are not checked.",
              "unsaved note above");
        check(below.size() == 2 && below[0] == "Not checked:" &&
              below[1] == "  unused MAT (DC005): missing include (+2 more)",
              "not-checked notes below");

        // ── ColumnMap ─────────────────────────────────────────────────────
        std::string ascii = "*PART   seed";
        check(dcColumnToBuffer(5, 9, DCAnsi, 65001, ascii) == 8, "ascii column maps 1:1");
        check(dcColumnToBuffer(1, 9, DCUtf8Bom, 65001, ascii) == 5, "line 1 of BOM file shifts 3");
        check(dcColumnToBuffer(2, 9, DCUtf8Bom, 65001, ascii) == 8, "line 2 of BOM file unshifted");
        check(dcColumnToBuffer(5, 9, DCUtf16LE, 1200, ascii) == -1, "utf-16 unmapped");
        // ANSI file held as UTF-8: each disk byte is one character.
        std::string accented = "caf\xC3\xA9 x";  // café x — é is 2 buffer bytes
        // Disk column 6 = 5 chars in: c,a,f,é,space = 6 buffer bytes (é is 2).
        check(dcColumnToBuffer(5, 6, DCAnsi, 65001, accented) == 6, "ansi-as-utf8 counts chars");
        check(dcColumnToBuffer(5, 6, DCUtf8, 65001, accented) == 5, "utf8 cookie maps bytes");
        check(dcColumnToBuffer(5, 99, DCAnsi, 65001, ascii) == (int)ascii.size(),
              "column clamps to line length");

        // ── Settings round-trip ───────────────────────────────────────────
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"dc-test-%d", getpid()]];
        NSString *file = [dir stringByAppendingPathComponent:@"settings.json"];
        dcSettingsSetPath(file.UTF8String);
        check(!dcSettingsDisabled() && dcMainDecksFor("/some/folder").empty(),
              "missing settings file means defaults");
        dcSettingsSetDisabled(true);
        dcSetMainDecks("/Some/Folder/", {"main.k", "  ", "other.key"});
        dcSettingsSave();
        check([[NSFileManager defaultManager] fileExistsAtPath:file], "settings file written");
        // Case-insensitive, slash-trimmed folder keys.
        auto decks = dcMainDecksFor("/some/folder");
        check(decks.size() == 2 && decks[0] == "main.k" && decks[1] == "other.key",
              "main decks round-trip, trimmed, case-insensitive key");
        dcSetMainDecks("/some/folder", {});
        check(dcMainDecksFor("/some/folder").empty(), "empty list removes the folder");
        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
    }
    printf("%d passed, %d failed\n", passed, failed);
    return failed ? 1 : 0;
}

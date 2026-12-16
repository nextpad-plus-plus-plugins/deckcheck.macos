// Panel.mm — Panel.cs ported to AppKit: the docked findings panel (summary
// label over a 4-column table; double-click jumps to the field) and the Main
// decks dialog. One table, one scroll bar at any panel height; rows are
// unsaved-change notes, then the findings, then the "Not checked" notes.
// NSTableView builds row views on demand, so tens of thousands of findings
// cost nothing until scrolled to (the virtual ListView of the original).

#import <Cocoa/Cocoa.h>
#include "Deckcheck.h"

// Row colors, semantic so dark mode works: errors red, warnings/unsaved-notes
// orange (the original's Firebrick / DarkGoldenrod), "Not checked" grey.
static NSColor *dcErrorColor()   { return [NSColor systemRedColor]; }
static NSColor *dcWarningColor() { return [NSColor systemOrangeColor]; }
static NSColor *dcNoteColor()    { return [NSColor secondaryLabelColor]; }

@interface DCPanelView () <NSTableViewDataSource, NSTableViewDelegate> {
    NSTextField *_summary;
    NSTableView *_table;
    NSScrollView *_scroll;
    std::vector<DCFinding> _rows;
    std::vector<std::string> _above, _below;
}
@end

@implementation DCPanelView

- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 900, 200)];
    if (!self) return nil;

    _summary = [NSTextField labelWithString:
        @"deckcheck: Plugins > deckcheck > Check model, or save a deck."];
    _summary.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    _summary.lineBreakMode = NSLineBreakByTruncatingTail;
    _summary.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_summary];

    _table = [NSTableView new];
    _table.allowsMultipleSelection = NO;
    _table.usesAlternatingRowBackgroundColors = NO;
    _table.rowHeight = 17;
    struct { NSString *title; CGFloat width; } cols[] = {
        {@"Severity", 70}, {@"Code", 60}, {@"Location", 180}, {@"Message", 700},
    };
    for (int i = 0; i < 4; i++) {
        NSTableColumn *c = [[NSTableColumn alloc]
            initWithIdentifier:[NSString stringWithFormat:@"c%d", i]];
        c.title = cols[i].title;
        c.width = cols[i].width;
        if (i == 3) c.minWidth = 200;
        [_table addTableColumn:c];
    }
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = @selector(rowActivated:);

    _scroll = [NSScrollView new];
    _scroll.documentView = _table;
    _scroll.hasVerticalScroller = YES;
    _scroll.hasHorizontalScroller = YES;
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_scroll];

    [NSLayoutConstraint activateConstraints:@[
        [_summary.topAnchor constraintEqualToAnchor:self.topAnchor constant:3],
        [_summary.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:6],
        [_summary.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-6],
        [_scroll.topAnchor constraintEqualToAnchor:_summary.bottomAnchor constant:3],
        [_scroll.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    return self;
}

// ── rows ───────────────────────────────────────────────────────────────────

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    return (NSInteger)(_above.size() + _rows.size() + _below.size());
}

// Cell text per (row, column), matching PanelText.Row: notes put their text
// in the Message column only.
- (NSString *)textForRow:(NSInteger)row column:(int)col color:(NSColor **)color {
    if (row < (NSInteger)_above.size()) {
        *color = dcWarningColor();
        return col == 3 ? [NSString stringWithUTF8String:_above[row].c_str()] : @"";
    }
    row -= _above.size();
    if (row < (NSInteger)_rows.size()) {
        const DCFinding &f = _rows[row];
        *color = f.severity == "error" ? dcErrorColor() : dcWarningColor();
        switch (col) {
            case 0: return [NSString stringWithUTF8String:f.severity.c_str()];
            case 1: return [NSString stringWithUTF8String:f.code.c_str()];
            case 2: return [NSString stringWithFormat:@"%s:%d", f.file.c_str(), f.line];
            default: return [NSString stringWithUTF8String:f.message.c_str()];
        }
    }
    row -= _rows.size();
    *color = dcNoteColor();
    return col == 3 ? [NSString stringWithUTF8String:_below[row].c_str()] : @"";
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)column
                  row:(NSInteger)row {
    NSTextField *text = [tv makeViewWithIdentifier:@"dcCell" owner:self];
    if (!text) {
        text = [NSTextField labelWithString:@""];
        text.identifier = @"dcCell";
        text.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
        text.lineBreakMode = NSLineBreakByTruncatingTail;
    }
    int col = [column.identifier substringFromIndex:1].intValue;
    NSColor *color = nil;
    text.stringValue = [self textForRow:row column:col color:&color];
    text.textColor = color;
    return text;
}

- (void)rowActivated:(id)sender {
    NSInteger row = _table.clickedRow < 0 ? _table.selectedRow : _table.clickedRow;
    NSInteger i = row - (NSInteger)_above.size();
    if (i < 0 || i >= (NSInteger)_rows.size()) return;  // note rows do nothing
    if (self.onJump) self.onJump(_rows[i]);
}

- (void)setRows:(std::vector<DCFinding>)rows
          above:(std::vector<std::string>)above
          below:(std::vector<std::string>)below {
    _rows = std::move(rows);
    _above = std::move(above);
    _below = std::move(below);
    [_table reloadData];
}

// ── Panel.cs public surface ────────────────────────────────────────────────

- (void)showMessage:(NSString *)message {
    _summary.stringValue = message;
    [self setRows:{} above:{} below:{}];
}

- (void)showRunning:(NSString *)file {
    _summary.stringValue = [NSString stringWithFormat:@"Checking the model of %@...",
                            file.lastPathComponent];
    [self setRows:{} above:{} below:{}];
}

- (void)showResult:(const DCResult &)r seconds:(double)seconds file:(NSString *)file
           unsaved:(const std::vector<std::string> &)unsaved {
    _summary.stringValue = [NSString stringWithUTF8String:
                            dcSummary(r, seconds, file.UTF8String).c_str()];
    std::vector<std::string> above, below;
    dcNoteRows(r, unsaved, &above, &below);
    [self setRows:r.diagnostics above:std::move(above) below:std::move(below)];
}

- (void)markEdited {
    NSString *suffix = @" (edited since check)";
    if (![_summary.stringValue hasSuffix:suffix])
        _summary.stringValue = [_summary.stringValue stringByAppendingString:suffix];
}

@end

// ── MainDecksDialog ────────────────────────────────────────────────────────

// Target/action receiver for the modal dialog's three buttons.
@interface DCMainDecksController : NSObject
@property(nonatomic, strong) NSTextView *text;
@property(nonatomic, copy) NSString *folder;
@end

@implementation DCMainDecksController
- (void)ok:(id)s     { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancel:(id)s { [NSApp stopModalWithCode:NSModalResponseCancel]; }
- (void)browse:(id)s {
    NSOpenPanel *open = [NSOpenPanel openPanel];
    open.directoryURL = [NSURL fileURLWithPath:self.folder];
    open.allowsMultipleSelection = YES;
    open.canChooseDirectories = NO;
    if ([open runModal] != NSModalResponseOK) return;
    NSString *prefix = [self.folder hasSuffix:@"/"] ? self.folder
                       : [self.folder stringByAppendingString:@"/"];
    for (NSURL *url in open.URLs) {
        NSString *f = url.path;
        NSString *rel = [f.lowercaseString hasPrefix:prefix.lowercaseString]
                        ? [f substringFromIndex:prefix.length] : f;
        NSString *existing = self.text.string;
        if (existing.length && ![existing hasSuffix:@"\n"])
            existing = [existing stringByAppendingString:@"\n"];
        self.text.string = [[existing stringByAppendingString:rel]
                            stringByAppendingString:@"\n"];
    }
}
@end

bool dcRunMainDecksDialog(NSString *folder, const std::vector<std::string> &current,
                          std::vector<std::string> *decks) {
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 520, 290)
                  styleMask:NSWindowStyleMaskTitled
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.title = @"deckcheck: main decks";
    NSView *content = panel.contentView;

    NSTextField *help = [NSTextField wrappingLabelWithString:
        [NSString stringWithFormat:
         @"Main decks for %@\nOne per line, relative to this folder. Leave empty to "
         @"let deckcheck find them: the decks in this folder that include the file.",
         folder]];
    help.frame = NSMakeRect(10, 230, 500, 50);
    [content addSubview:help];

    NSScrollView *scroll = [NSScrollView new];
    scroll.frame = NSMakeRect(10, 46, 500, 178);
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTextView *text = [[NSTextView alloc]
        initWithFrame:NSMakeRect(0, 0, scroll.contentSize.width, scroll.contentSize.height)];
    text.autoresizingMask = NSViewWidthSizable;
    text.richText = NO;
    text.font = [NSFont userFixedPitchFontOfSize:[NSFont smallSystemFontSize]];
    std::string joined;
    for (const std::string &d : current) {
        if (!joined.empty()) joined += "\n";
        joined += d;
    }
    text.string = [NSString stringWithUTF8String:joined.c_str()];
    scroll.documentView = text;
    [content addSubview:scroll];

    DCMainDecksController *c = [DCMainDecksController new];
    c.text = text;
    c.folder = folder;
    auto button = [&](NSString *title, NSRect frame, SEL action) {
        NSButton *b = [NSButton buttonWithTitle:title target:c action:action];
        b.frame = frame;
        b.bezelStyle = NSBezelStyleRounded;
        [content addSubview:b];
        return b;
    };
    button(@"Browse...", NSMakeRect(10, 10, 100, 28), @selector(browse:));
    NSButton *cancel = button(@"Cancel", NSMakeRect(318, 10, 92, 28), @selector(cancel:));
    NSButton *ok     = button(@"OK", NSMakeRect(416, 10, 92, 28), @selector(ok:));
    ok.keyEquivalent = @"\r";
    cancel.keyEquivalent = @"\033";

    [panel center];
    NSModalResponse r = [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
    if (r != NSModalResponseOK) return false;

    decks->clear();
    for (NSString *line in [text.string componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length) decks->push_back(trimmed.UTF8String);
    }
    return true;
}

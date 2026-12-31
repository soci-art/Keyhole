//  AppsUI.m - the "Apps" tab: choose an app, choose the dylibs to load into it, inject. (The work: AppInject.m.)
#import "AppInject.h"
#import "Bridge.h"
#import "Prefs.h"
#import "DylibStore.h"
#include <mach-o/loader.h>

// The icons come from SpringBoard once per app and are kept as files; a row shows a placeholder until its icon is there.
static UIImage *fitted(UIImage *i) {
    CGRect r = CGRectMake(0, 0, 36, 36); return [[[UIGraphicsImageRenderer alloc] initWithSize:r.size] imageWithActions:^(UIGraphicsImageRendererContext *c) { [[UIBezierPath bezierPathWithRoundedRect:r cornerRadius:8] addClip]; [i drawInRect:r]; }];
}
static UIImage *app_icon(NSString *bundle, void (^later)(UIImage *)) {
    static NSCache *cache; static dispatch_queue_t q; static NSString *dir; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; q = dispatch_queue_create("inject.icons", DISPATCH_QUEUE_SERIAL);
        dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES)[0] stringByAppendingPathComponent:@"icons"]; [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]; });
    UIImage *known = [cache objectForKey:bundle]; if (known) return known;
    dispatch_async(q, ^{ @autoreleasepool {
        UIImage *i = [cache objectForKey:bundle]; NSString *p = [dir stringByAppendingPathComponent:[bundle stringByAppendingString:@".png"]];
        if (!i) { i = [UIImage imageWithContentsOfFile:p]; if (!i && !rl_app_icon(bundle, p)) i = [UIImage imageWithContentsOfFile:p]; if (i) { i = fitted(i); [cache setObject:i forKey:bundle]; } }
        if (i) dispatch_async(dispatch_get_main_queue(), ^{ later(i); }); } });
    static UIImage *blank; if (!blank) blank = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(36, 36)] imageWithActions:^(UIGraphicsImageRendererContext *c) { [UIColor.tertiarySystemFillColor setFill]; [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 36, 36) cornerRadius:8] fill]; }];
    return blank;
}

// 0 = arm64, 1 = arm64e, -1 = unknown (App Store apps are arm64; apps from the App Store carry no pointers signatures)
static int app_arch(TargetApp *a) {
    if (!a.path.length || !a.executable.length) return -1;
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:[a.path stringByAppendingPathComponent:a.executable]];
    NSData *d = [h readDataUpToLength:sizeof(struct mach_header_64) error:nil];
    if (d.length < sizeof(struct mach_header_64)) return -1;
    const struct mach_header_64 *m = d.bytes;
    if (m->magic != MH_MAGIC_64 || m->cputype != CPU_TYPE_ARM64) return -1;
    return (m->cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E ? 1 : 0;
}
static NSString *arch_name(int a) { return a == 0 ? @"arm64" : a == 1 ? @"arm64e" : @"?"; }

// ---------------- one app ----------------
@interface AppPageController : UITableViewController <UIDocumentPickerDelegate>
- (instancetype)initWithApp:(TargetApp *)app;
@end
@implementation AppPageController { TargetApp *_app; NSArray<NSString *> *_dylibs; NSMutableArray<NSString *> *_selected; BOOL _busy; }
- (instancetype)initWithApp:(TargetApp *)app {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) { _app = app; self.title = app.name; _selected = [dylib_selected(app.bundle) mutableCopy] ?: [NSMutableArray array]; }
    return self;
}
- (void)reload { _dylibs = dylib_list(); [self.tableView reloadData]; }
- (void)viewDidLoad { [super viewDidLoad]; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return s ? 2 : MAX(_dylibs.count, 1); }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return s ? nil : T(@"Dylibs"); }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return s ? T(@"The dylibs are loaded when the app is entered and stay until the app is closed. Keep this app open in the background.") : nil;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (ip.section) {
        if (ip.row == 0) { cell.textLabel.text = T(@"Import dylib…"); cell.textLabel.textColor = self.view.tintColor; return cell; }
        BOOL on = app_is_running_tweaks(_app.bundle);
        cell.textLabel.textAlignment = NSTextAlignmentCenter; cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        cell.textLabel.text = _busy ? T(@"Injecting…") : on ? T(@"Open") : T(@"Inject");
        cell.textLabel.textColor = _busy ? UIColor.secondaryLabelColor : self.view.tintColor;
        return cell;
    }
    if (!_dylibs.count) { cell.textLabel.text = T(@"No dylib imported yet"); cell.textLabel.textColor = UIColor.secondaryLabelColor; cell.selectionStyle = UITableViewCellSelectionStyleNone; return cell; }
    NSString *name = _dylibs[ip.row]; int da = dylib_arch(name), aa = app_arch(_app);
    cell.textLabel.text = name;
    NSString *detail = [NSString stringWithFormat:@"%@", arch_name(da)];
    if (da >= 0 && aa >= 0 && da != aa) { detail = [detail stringByAppendingFormat:@" · %@", [NSString stringWithFormat:T(@"Architecture mismatch (app is %@)"), arch_name(aa)]]; cell.detailTextLabel.textColor = UIColor.systemRedColor; }
    else cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = detail; cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *sw = [UISwitch new]; sw.on = [_selected containsObject:name];
    [sw addAction:[UIAction actionWithHandler:^(UIAction *a) { BOOL on = ((UISwitch *)a.sender).on;
        if (on) { if (![self->_selected containsObject:name]) [self->_selected addObject:name]; }
        else [self->_selected removeObject:name];
        dylib_set_selected(self->_app.bundle, self->_selected); }] forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw; return cell;
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section != 0 || !_dylibs.count) return nil;
    NSString *name = _dylibs[ip.row];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:T(@"Delete") handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        dylib_delete(name); [self->_selected removeObject:name]; dylib_set_selected(self->_app.bundle, self->_selected);
        [self reload]; done(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0) return;
    if (ip.row == 0) {
        UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
        p.delegate = self; p.allowsMultipleSelection = YES; [self presentViewController:p animated:YES completion:nil]; return;
    }
    if (_busy) return; _busy = YES; [self reload];
    app_inject(_app.bundle, ^(NSString *error) { self->_busy = NO; [self reload];
        if (error) { UIAlertController *a = [UIAlertController alertControllerWithTitle:self->_app.name message:error preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:T(@"OK") style:UIAlertActionStyleCancel handler:nil]]; [self presentViewController:a animated:YES completion:nil]; return; }
        NSString *test = app_test_inject();
        rl_log(T(@"[APPS] injection test (JS): %@"), test); });
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSArray<NSString *> *before = dylib_list();
    for (NSURL *u in urls) { NSError *err = nil; if (!dylib_import(u, &err)) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"Import failed") message:err.localizedDescription ?: u.lastPathComponent preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:T(@"OK") style:UIAlertActionStyleCancel handler:nil]]; [self presentViewController:a animated:YES completion:nil]; } }
    [self reload];
    for (NSString *n in _dylibs) if (![before containsObject:n] && ![_selected containsObject:n]) [_selected addObject:n];
    dylib_set_selected(_app.bundle, _selected); [self.tableView reloadData];
}
@end

// ---------------- the apps ----------------
@interface AppsViewController () <UISearchResultsUpdating>
@end
@implementation AppsViewController { NSArray<TargetApp *> *_all; NSArray<TargetApp *> *_shown; UISearchController *_search; }
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = T(@"Apps");
    _search = [[UISearchController alloc] initWithSearchResultsController:nil];
    _search.searchResultsUpdater = self; _search.obscuresBackgroundDuringPresentation = NO;
    _search.searchBar.placeholder = T(@"Search apps");
    self.navigationItem.searchController = _search; self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)updateSearchResultsForSearchController:(UISearchController *)sc { [self filter]; }
- (void)filter {
    NSString *q = [_search.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!q.length) { _shown = _all; }
    else {
        NSMutableArray *m = [NSMutableArray array];
        for (TargetApp *a in _all) if ([a.name localizedCaseInsensitiveContainsString:q] || [a.bundle localizedCaseInsensitiveContainsString:q]) [m addObject:a];
        _shown = m;
    }
    [self.tableView reloadData];
}
static int app_group(TargetApp *a) {
    if (app_is_running_tweaks(a.bundle)) return 0;          // injected right now
    return dylib_selected(a.bundle).count ? 1 : 2;           // has dylibs chosen, then the rest
}
- (void)reload {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<TargetApp *> *all = app_list();
        NSArray<TargetApp *> *sorted = [all sortedArrayUsingComparator:^NSComparisonResult(TargetApp *x, TargetApp *y) {
            int gx = app_group(x), gy = app_group(y);
            if (gx != gy) return gx < gy ? NSOrderedAscending : NSOrderedDescending;
            return [x.name localizedCaseInsensitiveCompare:y.name];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{ self->_all = sorted; [self filter]; });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _shown.count; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return !g_rl_ready ? T(@"Tap Inject on the Log tab first.") : (_shown.count ? nil : T(@"No app found"));
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TargetApp *a = _shown[ip.row]; UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = a.name; __weak UITableViewCell *shown = cell; cell.imageView.image = app_icon(a.bundle, ^(UIImage *i) { shown.imageView.image = i; });
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator; cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    NSArray<NSString *> *sel = dylib_selected(a.bundle);
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@", sel.count ? [NSString stringWithFormat:T(@"%lu dylib(s)"), (unsigned long)sel.count] : T(@"No dylib"),
                                 app_is_running_tweaks(a.bundle) ? [@" · " stringByAppendingString:T(@"running")] : @""];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    AppPageController *page = [[AppPageController alloc] initWithApp:_shown[ip.row]];
    [self.navigationController pushViewController:page animated:YES];
}
@end

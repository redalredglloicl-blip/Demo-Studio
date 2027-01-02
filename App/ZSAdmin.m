#import "ZSAdmin.h"
#import "ZSFirebase.h"
#import "ZSTheme.h"

// Admin screens over Firestore REST. Every write goes through Rules;
// this UI is only shown to a verified admin and grants nothing by itself.
// Deliberately absent: ban/unban, grant/revoke admin, custom claims,
// Auth-account disable/delete (console/Admin SDK only, no fake buttons).

static NSString *ZSAdminLoc(NSString *ar, NSString *en) {
    return ZSFBLocalized(ar, en);
}
static UITableViewCell *ZSAdminCell(NSString *symbol, UIColor *color,
                                    NSString *title, NSString *subtitle) {
    UITableViewCell *c = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.textLabel.text = title;
    c.detailTextLabel.text = subtitle;
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    c.detailTextLabel.numberOfLines = 0;
    c.imageView.image = [UIImage systemImageNamed:symbol];
    [ZSTheme styleIconView:c.imageView color:color]; // fixed color, 52 tile
    return c;
}
static NSString *ZSAdminDateText(NSDate *date) {
    if (![date isKindOfClass:NSDate.class]) return @"";
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateStyle = NSDateFormatterMediumStyle;
    f.timeStyle = NSDateFormatterShortStyle;
    return [f stringFromDate:date];
}
static void ZSAdminAlert(UIViewController *vc, NSString *title, NSString *message) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSAdminLoc(@"حسناً", @"OK")
        style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
// One-field editor (text/number/url) used by config + flags + notes.
static void ZSAdminEditField(UIViewController *vc, NSString *title,
                             NSString *current, BOOL numeric,
                             void (^save)(NSString *value)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current ?: @"";
        if (numeric) field.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [a addAction:[UIAlertAction actionWithTitle:ZSAdminLoc(@"إلغاء", @"Cancel")
        style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:ZSAdminLoc(@"حفظ", @"Save")
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            save(a.textFields.firstObject.text ?: @"");
        }]];
    [vc presentViewController:a animated:YES completion:nil];
}

static UIViewController *ZSAdminFlagsController(NSDictionary *config);
static UIViewController *ZSAdminAnnouncementsController(void);
static UIViewController *ZSAdminReportsController(void);
static UIViewController *ZSAdminUsersController(void);

// Owner-chosen update link (e.g. MediaFire): empty = no button; otherwise
// it must be a real http/https URL. No default link is ever shown.
static BOOL ZSAdminValidUpdateURL(NSString *url) {
    if (![url isKindOfClass:NSString.class] || !url.length) return YES;
    NSURL *u = [NSURL URLWithString:url];
    return u && ([u.scheme isEqualToString:@"https"] ||
                 [u.scheme isEqualToString:@"http"]) && u.host.length > 0;
}

// Saves the full config/app document (Rules require the complete shape).
static void ZSAdminSaveConfig(UIViewController *vc, NSDictionary *config,
                              void (^done)(BOOL ok)) {
    NSString *updateUrl = [config[@"updateUrl"] isKindOfClass:NSString.class]
        ? [config[@"updateUrl"] stringByTrimmingCharactersInSet:
              NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    if (!ZSAdminValidUpdateURL(updateUrl)) {
        ZSAdminAlert(vc, ZSAdminLoc(@"رابط غير صالح", @"Invalid URL"),
            ZSAdminLoc(@"رابط التحديث يجب أن يبدأ بـ http:// أو https:// أو يُترك فارغاً.",
                       @"The update URL must start with http:// or https://, or be left empty."));
        if (done) done(NO);
        return;
    }
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"maintenance"] = @([config[@"maintenance"] boolValue]);
    for (NSString *k in @[@"maintenanceMessageAr", @"maintenanceMessageEn",
                          @"latestVersion", @"updateUrl",
                          @"updateMessageAr", @"updateMessageEn"]) {
        id v = config[k];
        f[k] = [v isKindOfClass:NSString.class] ? v : @"";
    }
    f[@"updateUrl"] = updateUrl;
    NSInteger minBuild = [config[@"minBuild"] integerValue];
    NSInteger latestBuild = [config[@"latestBuild"] integerValue];
    f[@"minBuild"] = @(MAX(minBuild, 0));
    f[@"latestBuild"] = @(MAX(latestBuild, MAX(minBuild, 0)));
    NSDictionary *flags = config[@"flags"];
    f[@"flags"] = [flags isKindOfClass:NSDictionary.class] ? flags : @{};
    f[@"updatedBy"] = ZSFBUserID() ?: @"";
    ZSFBWriteDocument(@"config/app", f, @[@"updatedAt"], nil,
        ^(BOOL ok, NSString *message) {
        if (!ok)
            ZSAdminAlert(vc, ZSAdminLoc(@"فشل الحفظ", @"Save Failed"),
                         message ?: @"");
        // Keep this device's config/developer-username/forced-update
        // caches in sync with what was just saved, so Settings and
        // the forced screen agree without waiting for a fetch. A
        // cleared forced update clears the cached forced state here;
        // a set one is cached even though the admin is exempt.
        else ZSFBNoteConfigSaved(f);
        if (done) done(ok);
    });
}

// MARK: - Dashboard
@interface ZSAdminViewController : UITableViewController
@property (nonatomic, strong) NSMutableDictionary *stats;
@property (nonatomic, strong) NSDictionary *config;
@end
@implementation ZSAdminViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAdminLoc(@"إدارة Demo Studio", @"Demo Studio Admin");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.stats = [NSMutableDictionary dictionary];
    self.config = ZSFBConfig();
    [self reloadStats];
    ZSFBGetDocument(@"config/app", YES,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        if (exists && fields) {
            NSMutableDictionary *merged = [ZSFBConfig() mutableCopy];
            [merged addEntriesFromDictionary:fields];
            self.config = merged;
            [self.tableView reloadData];
        }
    });
}
- (void)reloadStats {
    __weak typeof(self) weak = self;
    ZSFBCountCollection(@"users", nil, nil, nil,
        ^(NSInteger n, NSString *m) {
        weak.stats[@"users"] = m ? @"—" : [NSString stringWithFormat:@"%ld", (long)n];
        [weak.tableView reloadData];
    });
    ZSFBCountCollection(@"reports", @"status", @"EQUAL", @"new",
        ^(NSInteger n, NSString *m) {
        weak.stats[@"newReports"] = m ? @"—" : [NSString stringWithFormat:@"%ld", (long)n];
        [weak.tableView reloadData];
    });
    ZSFBCountCollection(@"reports", nil, nil, nil,
        ^(NSInteger n, NSString *m) {
        weak.stats[@"reports"] = m ? @"—" : [NSString stringWithFormat:@"%ld", (long)n];
        [weak.tableView reloadData];
    });
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDate *today = [cal startOfDayForDate:NSDate.date];
    ZSFBCountCollection(@"users", @"lastSeenAt", @"GREATER_THAN_OR_EQUAL", today,
        ^(NSInteger n, NSString *m) {
        weak.stats[@"activeToday"] = m ? @"—" : [NSString stringWithFormat:@"%ld", (long)n];
        [weak.tableView reloadData];
    });
    ZSFBCountCollection(@"announcements", @"active", @"EQUAL", @YES,
        ^(NSInteger n, NSString *m) {
        weak.stats[@"announcements"] = m ? @"—" : [NSString stringWithFormat:@"%ld", (long)n];
        [weak.tableView reloadData];
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 3; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? 5 : (s == 1 ? 12 : 4);
}
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s {
    return @[ZSAdminLoc(@"الإحصائيات", @"Statistics"),
             ZSAdminLoc(@"الصيانة والتحديث", @"Maintenance and Update"),
             ZSAdminLoc(@"الإدارة", @"Management")][s];
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    NSDictionary *c = self.config ?: @{};
    if (i.section == 0) {
        NSArray *rows = @[
            @[@"person.2.fill", UIColor.systemBlueColor,
              ZSAdminLoc(@"المستخدمون", @"Users"), self.stats[@"users"] ?: @"…"],
            @[@"person.crop.circle.badge.checkmark", UIColor.systemGreenColor,
              ZSAdminLoc(@"نشطون اليوم", @"Active Today"), self.stats[@"activeToday"] ?: @"…"],
            @[@"exclamationmark.bubble.fill", UIColor.systemOrangeColor,
              ZSAdminLoc(@"بلاغات جديدة", @"New Reports"), self.stats[@"newReports"] ?: @"…"],
            @[@"tray.full.fill", UIColor.systemPurpleColor,
              ZSAdminLoc(@"كل البلاغات", @"All Reports"), self.stats[@"reports"] ?: @"…"],
            @[@"megaphone.fill", UIColor.systemPinkColor,
              ZSAdminLoc(@"إعلانات نشطة", @"Active Announcements"), self.stats[@"announcements"] ?: @"…"]];
        NSArray *r = rows[i.row];
        UITableViewCell *cell = ZSAdminCell(r[0], r[1], r[2], @"");
        cell.accessoryView = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 70, 30)];
        UILabel *value = (UILabel *)cell.accessoryView;
        value.text = r[3]; value.textAlignment = NSTextAlignmentNatural;
        value.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        value.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (i.section == 1) {
        switch (i.row) {
            case 0: {
                UITableViewCell *cell = ZSAdminCell(@"wrench.and.screwdriver.fill",
                    UIColor.systemOrangeColor,
                    ZSAdminLoc(@"وضع الصيانة", @"Maintenance Mode"), @"");
                UISwitch *sw = [UISwitch new];
                sw.on = [c[@"maintenance"] boolValue];
                [sw addTarget:self action:@selector(maintenanceToggled:)
                    forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                return cell;
            }
            case 1: {
                // Forced update/disable version: normal users only,
                // admin/management exempt, activates after login +
                // account verification. Turning it off clears the
                // minimum build/version as well as the flag.
                UITableViewCell *cell = ZSAdminCell(@"arrow.down.circle.fill",
                    UIColor.systemBlueColor,
                    ZSAdminLoc(@"التحديث الإجباري", @"Forced Update"),
                    ZSAdminLoc(@"للمستخدمين العاديين فقط · الإدارة مستثناة",
                               @"Normal users only · admin exempt"));
                UISwitch *sw = [UISwitch new];
                sw.on = [self forcedUpdateOn];
                [sw addTarget:self action:@selector(forcedUpdateToggled:)
                    forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                return cell;
            }
            case 2: return ZSAdminCell(@"text.bubble.fill", UIColor.systemOrangeColor,
                ZSAdminLoc(@"رسالة الصيانة (عربي)", @"Maintenance Message (Arabic)"),
                c[@"maintenanceMessageAr"] ?: @"");
            case 3: return ZSAdminCell(@"text.bubble.fill", UIColor.systemOrangeColor,
                ZSAdminLoc(@"رسالة الصيانة (إنجليزي)", @"Maintenance Message (English)"),
                c[@"maintenanceMessageEn"] ?: @"");
            case 4: return ZSAdminCell(@"arrow.down.circle.fill", UIColor.systemBlueColor,
                ZSAdminLoc(@"أدنى بناء مدعوم", @"Minimum Supported Build"),
                [NSString stringWithFormat:@"%ld", (long)[c[@"minBuild"] integerValue]]);
            case 5: {
                NSString *minVersion =
                    [c[@"flags"] isKindOfClass:NSDictionary.class]
                        ? c[@"flags"][@"forcedUpdateMinVersion"] : nil;
                return ZSAdminCell(@"number.circle.fill", UIColor.systemBlueColor,
                    ZSAdminLoc(@"أدنى إصدار مدعوم", @"Minimum Supported Version"),
                    [minVersion isKindOfClass:NSString.class]
                        ? minVersion : @"");
            }
            case 6: return ZSAdminCell(@"arrow.up.circle.fill", UIColor.systemGreenColor,
                ZSAdminLoc(@"أحدث بناء", @"Latest Build"),
                [NSString stringWithFormat:@"%ld", (long)[c[@"latestBuild"] integerValue]]);
            case 7: return ZSAdminCell(@"number.circle.fill", UIColor.systemTealColor,
                ZSAdminLoc(@"أحدث إصدار", @"Latest Version"), c[@"latestVersion"] ?: @"");
            case 8: return ZSAdminCell(@"link.circle.fill", UIColor.systemIndigoColor,
                ZSAdminLoc(@"رابط التحديث", @"Update URL"), c[@"updateUrl"] ?: @"");
            case 9: return ZSAdminCell(@"text.bubble.fill", UIColor.systemBlueColor,
                ZSAdminLoc(@"رسالة التحديث (عربي)", @"Update Message (Arabic)"),
                c[@"updateMessageAr"] ?: @"");
            case 10: return ZSAdminCell(@"text.bubble.fill", UIColor.systemBlueColor,
                ZSAdminLoc(@"رسالة التحديث (إنجليزي)", @"Update Message (English)"),
                c[@"updateMessageEn"] ?: @"");
            default: {
                NSString *dev = [c[@"flags"] isKindOfClass:NSDictionary.class]
                    ? c[@"flags"][@"developerUsername"] : nil;
                return ZSAdminCell(@"person.crop.circle.fill",
                    UIColor.systemTealColor,
                    ZSAdminLoc(@"يوزر المطور", @"Developer Username"),
                    [dev isKindOfClass:NSString.class] && dev.length
                        ? dev : @"@nopiae");
            }
        }
    }
    NSArray *rows = @[
        @[@"flag.fill", UIColor.systemPurpleColor,
          ZSAdminLoc(@"أعلام الميزات", @"Feature Flags")],
        @[@"megaphone.fill", UIColor.systemPinkColor,
          ZSAdminLoc(@"الإعلانات", @"Announcements")],
        @[@"exclamationmark.bubble.fill", UIColor.systemOrangeColor,
          ZSAdminLoc(@"البلاغات", @"Reports")],
        @[@"person.2.fill", UIColor.systemBlueColor,
          ZSAdminLoc(@"المستخدمون", @"Users")]];
    NSArray *r = rows[i.row];
    UITableViewCell *cell = ZSAdminCell(r[0], r[1], r[2], @"");
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)saveConfigKey:(NSString *)key value:(id)value {
    NSMutableDictionary *config = [self.config mutableCopy];
    config[key] = value;
    __weak typeof(self) weak = self;
    ZSAdminSaveConfig(self, config, ^(BOOL ok) {
        if (ok) weak.config = config;
        [weak.tableView reloadData];
    });
}
- (void)maintenanceToggled:(UISwitch *)sw {
    [self saveConfigKey:@"maintenance" value:@(sw.on)];
}
- (BOOL)forcedUpdateOn {
    NSDictionary *flags = [self.config[@"flags"]
        isKindOfClass:NSDictionary.class] ? self.config[@"flags"] : @{};
    id enabled = flags[@"forcedUpdateEnabled"];
    if ([enabled isKindOfClass:NSNumber.class]) return [enabled boolValue];
    // Legacy config with only a minimum set counts as on.
    id minVersion = flags[@"forcedUpdateMinVersion"];
    return [self.config[@"minBuild"] integerValue] > 0 ||
           ([minVersion isKindOfClass:NSString.class] &&
            [minVersion length] > 0);
}
- (void)saveConfigMutation:(void (^)(NSMutableDictionary *config,
                                     NSMutableDictionary *flags))mutate {
    NSMutableDictionary *config = [self.config mutableCopy];
    NSMutableDictionary *flags =
        [config[@"flags"] isKindOfClass:NSDictionary.class]
            ? [config[@"flags"] mutableCopy]
            : [NSMutableDictionary dictionary];
    mutate(config, flags);
    config[@"flags"] = flags;
    __weak typeof(self) weak = self;
    ZSAdminSaveConfig(self, config, ^(BOOL ok) {
        if (ok) weak.config = config;
        [weak.tableView reloadData];
    });
}
- (void)forcedUpdateToggled:(UISwitch *)sw {
    BOOL on = sw.on;
    [self saveConfigMutation:^(NSMutableDictionary *config,
                               NSMutableDictionary *flags) {
        if (on) {
            flags[@"forcedUpdateEnabled"] = @YES;
            // Enabling with no minimum disables the current version
            // for normal users: require the latest build when one is
            // already published, otherwise the next build.
            id minVersion = flags[@"forcedUpdateMinVersion"];
            if ([config[@"minBuild"] integerValue] <= 0 &&
                !([minVersion isKindOfClass:NSString.class] &&
                  [minVersion length])) {
                NSInteger latest = [config[@"latestBuild"] integerValue];
                config[@"minBuild"] = @(latest > ZSFBCurrentBuild()
                    ? latest : ZSFBCurrentBuild() + 1);
            }
        } else {
            // Clear: flag off and both minimums removed, so no stale
            // minimum can re-gate anyone after the clear.
            flags[@"forcedUpdateEnabled"] = @NO;
            config[@"minBuild"] = @0;
            [flags removeObjectForKey:@"forcedUpdateMinVersion"];
        }
    }];
}
- (void)editMinBuild {
    __weak typeof(self) weak = self;
    ZSAdminEditField(self,
        ZSAdminLoc(@"أدنى بناء مدعوم", @"Minimum Supported Build"),
        [NSString stringWithFormat:@"%ld",
            (long)[self.config[@"minBuild"] integerValue]], YES,
        ^(NSString *value) {
        NSInteger minBuild = MAX([value integerValue], 0);
        [weak saveConfigMutation:^(NSMutableDictionary *config,
                                   NSMutableDictionary *flags) {
            config[@"minBuild"] = @(minBuild);
            if (minBuild > 0) flags[@"forcedUpdateEnabled"] = @YES;
            else {
                flags[@"forcedUpdateEnabled"] = @NO;
                [flags removeObjectForKey:@"forcedUpdateMinVersion"];
            }
        }];
    });
}
- (void)editMinVersion {
    NSString *current = [self.config[@"flags"]
        isKindOfClass:NSDictionary.class]
        ? self.config[@"flags"][@"forcedUpdateMinVersion"] : nil;
    __weak typeof(self) weak = self;
    ZSAdminEditField(self,
        ZSAdminLoc(@"أدنى إصدار مدعوم", @"Minimum Supported Version"),
        [current isKindOfClass:NSString.class] ? current : @"", NO,
        ^(NSString *value) {
        NSString *clean = [value stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [weak saveConfigMutation:^(NSMutableDictionary *config,
                                   NSMutableDictionary *flags) {
            if (clean.length) {
                flags[@"forcedUpdateMinVersion"] = clean;
                flags[@"forcedUpdateEnabled"] = @YES;
            } else {
                [flags removeObjectForKey:@"forcedUpdateMinVersion"];
            }
        }];
    });
}
- (void)editConfigKey:(NSString *)key title:(NSString *)title numeric:(BOOL)numeric {
    id current = self.config[key];
    NSString *text = [current isKindOfClass:NSNumber.class]
        ? [current stringValue] : (current ?: @"");
    __weak typeof(self) weak = self;
    ZSAdminEditField(self, title, text, numeric, ^(NSString *value) {
        [weak saveConfigKey:key
                      value:numeric ? @([value integerValue]) : value];
    });
}
// Developer username lives in flags map: Firestore rules hasOnly() on
// config/app keys, flags is the sanctioned extensible field. Settings
// reads flags.developerUsername via ZSFBFlagString, fallback @nopiae.
- (void)editDeveloperUsername {
    NSString *current = [self.config[@"flags"] isKindOfClass:NSDictionary.class]
        ? self.config[@"flags"][@"developerUsername"] : nil;
    if (![current isKindOfClass:NSString.class] || !current.length)
        current = @"@nopiae";
    __weak typeof(self) weak = self;
    ZSAdminEditField(self,
        ZSAdminLoc(@"يوزر المطور", @"Developer Username"), current, NO,
        ^(NSString *value) {
        NSString *clean = [value stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (clean.length && ![clean hasPrefix:@"@"])
            clean = [@"@" stringByAppendingString:clean];
        NSMutableDictionary *config = [weak.config mutableCopy];
        NSMutableDictionary *flags =
            [config[@"flags"] isKindOfClass:NSDictionary.class]
                ? [config[@"flags"] mutableCopy]
                : [NSMutableDictionary dictionary];
        if (clean.length) flags[@"developerUsername"] = clean;
        else [flags removeObjectForKey:@"developerUsername"];
        config[@"flags"] = flags;
        ZSAdminSaveConfig(weak, config, ^(BOOL ok) {
            if (ok) {
                weak.config = config;
                [NSUserDefaults.standardUserDefaults
                    setObject:clean.length ? clean : @"@nopiae"
                    forKey:@"ZSDeveloperUsernameCache"];
            }
            [weak.tableView reloadData];
        });
    });
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (i.section == 1) {
        switch (i.row) {
            case 2: [self editConfigKey:@"maintenanceMessageAr"
                title:ZSAdminLoc(@"رسالة الصيانة (عربي)", @"Maintenance Message (Arabic)")
                numeric:NO]; break;
            case 3: [self editConfigKey:@"maintenanceMessageEn"
                title:ZSAdminLoc(@"رسالة الصيانة (إنجليزي)", @"Maintenance Message (English)")
                numeric:NO]; break;
            case 4: [self editMinBuild]; break;
            case 5: [self editMinVersion]; break;
            case 6: [self editConfigKey:@"latestBuild"
                title:ZSAdminLoc(@"أحدث بناء", @"Latest Build") numeric:YES]; break;
            case 7: [self editConfigKey:@"latestVersion"
                title:ZSAdminLoc(@"أحدث إصدار", @"Latest Version") numeric:NO]; break;
            case 8: [self editConfigKey:@"updateUrl"
                title:ZSAdminLoc(@"رابط التحديث", @"Update URL") numeric:NO]; break;
            case 9: [self editConfigKey:@"updateMessageAr"
                title:ZSAdminLoc(@"رسالة التحديث (عربي)", @"Update Message (Arabic)")
                numeric:NO]; break;
            case 10: [self editConfigKey:@"updateMessageEn"
                title:ZSAdminLoc(@"رسالة التحديث (إنجليزي)", @"Update Message (English)")
                numeric:NO]; break;
            case 11: [self editDeveloperUsername]; break;
        }
        return;
    }
    if (i.section != 2) return;
    UIViewController *next = nil;
    switch (i.row) {
        case 0: next = ZSAdminFlagsController(self.config); break;
        case 1: next = ZSAdminAnnouncementsController(); break;
        case 2: next = ZSAdminReportsController(); break;
        case 3: next = ZSAdminUsersController(); break;
    }
    if (next) [self.navigationController pushViewController:next animated:YES];
}
@end

// MARK: - Feature flags
@interface ZSAdminFlagsViewController : UITableViewController
@property (nonatomic, strong) NSMutableDictionary *config;
@property (nonatomic, strong) NSMutableDictionary *flags;
@end
@implementation ZSAdminFlagsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAdminLoc(@"أعلام الميزات", @"Feature Flags");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.flags = [self.config[@"flags"] mutableCopy] ?: [NSMutableDictionary dictionary];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
        target:self action:@selector(addFlag)];
}
- (NSArray<NSString *> *)keys {
    return [self.flags.allKeys sortedArrayUsingSelector:@selector(compare:)];
}
- (void)saveFlags {
    NSMutableDictionary *config = [self.config mutableCopy];
    config[@"flags"] = [self.flags copy];
    __weak typeof(self) weak = self;
    ZSAdminSaveConfig(self, config, ^(BOOL ok) {
        if (ok) weak.config = config;
        [weak.tableView reloadData];
    });
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.flags.count ?: 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (!self.flags.count)
        return ZSAdminCell(@"flag.fill", UIColor.systemGrayColor,
                           ZSAdminLoc(@"لا توجد أعلام", @"No Flags"), @"");
    NSString *key = [self keys][i.row];
    id value = self.flags[key];
    BOOL isBool = [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
    UITableViewCell *cell = ZSAdminCell(@"flag.fill", UIColor.systemPurpleColor,
        key, isBool ? @"" : [value description]);
    if (isBool) {
        UISwitch *sw = [UISwitch new];
        sw.on = [value boolValue]; sw.tag = i.row;
        [sw addTarget:self action:@selector(flagToggled:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}
- (void)flagToggled:(UISwitch *)sw {
    NSString *key = [self keys][sw.tag];
    self.flags[key] = @(sw.on);
    [self saveFlags];
}
- (void)addFlag {
    __weak typeof(self) weak = self;
    ZSAdminEditField(self, ZSAdminLoc(@"اسم العلم", @"Flag Name"), @"", NO,
        ^(NSString *key) {
        NSString *trimmed = [key stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
        if (!trimmed.length) return;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:trimmed message:nil
            preferredStyle:UIAlertControllerStyleActionSheet];
        [a addAction:[UIAlertAction
            actionWithTitle:ZSAdminLoc(@"مفعّل / معطّل", @"On / Off")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                weak.flags[trimmed] = @YES; [weak saveFlags];
            }]];
        [a addAction:[UIAlertAction
            actionWithTitle:ZSAdminLoc(@"نص", @"Text")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                ZSAdminEditField(weak, trimmed, @"", NO, ^(NSString *value) {
                    weak.flags[trimmed] = value; [weak saveFlags];
                });
            }]];
        [a addAction:[UIAlertAction actionWithTitle:ZSAdminLoc(@"إلغاء", @"Cancel")
            style:UIAlertActionStyleCancel handler:nil]];
        a.popoverPresentationController.sourceView = weak.view;
        [weak presentViewController:a animated:YES completion:nil];
    });
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (!self.flags.count) return;
    NSString *key = [self keys][i.row];
    id value = self.flags[key];
    BOOL isBool = [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
    if (isBool) return;
    __weak typeof(self) weak = self;
    ZSAdminEditField(self, key, [value description], NO, ^(NSString *v) {
        weak.flags[key] = v; [weak saveFlags];
    });
}
- (BOOL)tableView:(UITableView *)t canEditRowAtIndexPath:(NSIndexPath *)i {
    return self.flags.count > 0;
}
- (void)tableView:(UITableView *)t commitEditingStyle:(UITableViewCellEditingStyle)style
    forRowAtIndexPath:(NSIndexPath *)i {
    if (style != UITableViewCellEditingStyleDelete) return;
    [self.flags removeObjectForKey:[self keys][i.row]];
    [self saveFlags];
}
@end
static UIViewController *ZSAdminFlagsController(NSDictionary *config) {
    ZSAdminFlagsViewController *vc = [[ZSAdminFlagsViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
    vc.config = [config mutableCopy];
    return vc;
}

// MARK: - Announcements CRUD
@interface ZSAdminAnnouncementEditViewController : UITableViewController
@property (nonatomic, strong) NSMutableDictionary *item; // nil id = new
@property (nonatomic, copy) void (^saved)(void);
@end
@implementation ZSAdminAnnouncementEditViewController
- (NSArray<NSArray *> *)fields {
    return @[@[@"titleAr", ZSAdminLoc(@"العنوان (عربي)", @"Title (Arabic)")],
             @[@"bodyAr", ZSAdminLoc(@"النص (عربي)", @"Body (Arabic)")],
             @[@"titleEn", ZSAdminLoc(@"العنوان (إنجليزي)", @"Title (English)")],
             @[@"bodyEn", ZSAdminLoc(@"النص (إنجليزي)", @"Body (English)")],
             @[@"priority", ZSAdminLoc(@"الأولوية 0-100", @"Priority 0-100")]];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.item[@"_id"]
        ? ZSAdminLoc(@"تعديل إعلان", @"Edit Announcement")
        : ZSAdminLoc(@"إعلان جديد", @"New Announcement");
    if (!self.item) self.item = [NSMutableDictionary dictionary];
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:ZSAdminLoc(@"حفظ", @"Save") style:UIBarButtonItemStyleDone
        target:self action:@selector(saveTapped)];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 2; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? [self fields].count : 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (i.section == 1) {
        UITableViewCell *cell = ZSAdminCell(@"megaphone.fill",
            UIColor.systemPinkColor, ZSAdminLoc(@"نشط", @"Active"), @"");
        UISwitch *sw = [UISwitch new];
        sw.on = self.item[@"active"] ? [self.item[@"active"] boolValue] : YES;
        [sw addTarget:self action:@selector(activeToggled:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSArray *field = [self fields][i.row];
    id value = self.item[field[0]];
    NSString *text = [value isKindOfClass:NSNumber.class]
        ? [value stringValue] : (value ?: @"");
    UITableViewCell *cell = ZSAdminCell(@"text.bubble.fill",
        UIColor.systemPinkColor, field[1], text);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)activeToggled:(UISwitch *)sw { self.item[@"active"] = @(sw.on); }
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (i.section != 0) return;
    NSArray *field = [self fields][i.row];
    id value = self.item[field[0]];
    NSString *text = [value isKindOfClass:NSNumber.class]
        ? [value stringValue] : (value ?: @"");
    BOOL numeric = [field[0] isEqualToString:@"priority"];
    __weak typeof(self) weak = self;
    ZSAdminEditField(self, field[1], text, numeric, ^(NSString *v) {
        weak.item[field[0]] = numeric
            ? @(MIN(MAX([v integerValue], 0), 100)) : v;
        [weak.tableView reloadData];
    });
}
- (void)saveTapped {
    NSString *titleAr = self.item[@"titleAr"] ?: @"";
    NSString *bodyAr = self.item[@"bodyAr"] ?: @"";
    if (!titleAr.length || !bodyAr.length) {
        ZSAdminAlert(self, ZSAdminLoc(@"أكمل الإعلان", @"Complete the Announcement"),
            ZSAdminLoc(@"العنوان والنص بالعربي مطلوبان.",
                       @"Arabic title and body are required."));
        return;
    }
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"titleAr"] = titleAr; f[@"bodyAr"] = bodyAr;
    f[@"titleEn"] = self.item[@"titleEn"] ?: @"";
    f[@"bodyEn"] = self.item[@"bodyEn"] ?: @"";
    f[@"active"] = self.item[@"active"] ?: @YES;
    f[@"priority"] = self.item[@"priority"] ?: @0;
    if (self.item[@"startsAt"]) f[@"startsAt"] = self.item[@"startsAt"];
    if (self.item[@"endsAt"]) f[@"endsAt"] = self.item[@"endsAt"];
    f[@"createdBy"] = ZSFBUserID() ?: @"";
    NSString *docID = self.item[@"_id"] ?: NSUUID.UUID.UUIDString;
    NSArray *times = self.item[@"_id"] ? @[@"updatedAt"]
                                       : @[@"createdAt", @"updatedAt"];
    __weak typeof(self) weak = self;
    ZSFBWriteDocument([@"announcements/" stringByAppendingString:docID],
                      f, times, nil, ^(BOOL ok, NSString *message) {
        if (ok) {
            if (weak.saved) weak.saved();
            [weak.navigationController popViewControllerAnimated:YES];
        } else {
            ZSAdminAlert(weak, ZSAdminLoc(@"فشل الحفظ", @"Save Failed"),
                         message ?: @"");
        }
    });
}
@end

@interface ZSAdminAnnouncementsViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic) BOOL loaded;
@end
@implementation ZSAdminAnnouncementsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAdminLoc(@"الإعلانات", @"Announcements");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
        target:self action:@selector(addTapped)];
    [self reload];
}
- (void)reload {
    __weak typeof(self) weak = self;
    ZSFBQueryCollection(@"announcements", nil, nil, nil, @"priority", YES, 50,
        ^(NSArray *rows, NSString *message) {
        weak.items = rows ?: @[]; weak.loaded = YES;
        [weak.tableView reloadData];
    });
}
- (void)addTapped { [self editItem:nil]; }
- (void)editItem:(NSDictionary *)item {
    ZSAdminAnnouncementEditViewController *vc =
        [[ZSAdminAnnouncementEditViewController alloc]
            initWithStyle:UITableViewStyleInsetGrouped];
    vc.item = [item mutableCopy];
    __weak typeof(self) weak = self;
    vc.saved = ^{ [weak reload]; };
    [self.navigationController pushViewController:vc animated:YES];
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.items.count ?: 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (!self.items.count)
        return ZSAdminCell(@"megaphone.fill", UIColor.systemGrayColor,
            self.loaded ? ZSAdminLoc(@"لا توجد إعلانات", @"No Announcements")
                        : ZSAdminLoc(@"جارٍ التحميل…", @"Loading…"), @"");
    NSDictionary *item = self.items[i.row];
    NSString *subtitle = [NSString stringWithFormat:@"%@ · %@",
        [item[@"active"] boolValue] ? ZSAdminLoc(@"نشط", @"Active")
                                    : ZSAdminLoc(@"متوقف", @"Inactive"),
        item[@"bodyAr"] ?: @""];
    UITableViewCell *cell = ZSAdminCell(@"megaphone.fill", UIColor.systemPinkColor,
                                        item[@"titleAr"] ?: @"", subtitle);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (self.items.count) [self editItem:self.items[i.row]];
}
- (BOOL)tableView:(UITableView *)t canEditRowAtIndexPath:(NSIndexPath *)i {
    return self.items.count > 0;
}
- (void)tableView:(UITableView *)t commitEditingStyle:(UITableViewCellEditingStyle)style
    forRowAtIndexPath:(NSIndexPath *)i {
    if (style != UITableViewCellEditingStyleDelete || !self.items.count) return;
    NSString *docID = self.items[i.row][@"_id"];
    __weak typeof(self) weak = self;
    ZSFBDeleteDocument([@"announcements/" stringByAppendingString:docID],
        ^(BOOL ok, NSString *m) { [weak reload]; });
}
@end
static UIViewController *ZSAdminAnnouncementsController(void) {
    return [[ZSAdminAnnouncementsViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}

// MARK: - Reports triage
@interface ZSAdminReportsViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic) BOOL loaded;
@end
@implementation ZSAdminReportsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAdminLoc(@"البلاغات", @"Reports");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    [self reload];
}
- (void)reload {
    __weak typeof(self) weak = self;
    ZSFBQueryCollection(@"reports", nil, nil, nil, @"createdAt", YES, 50,
        ^(NSArray *rows, NSString *message) {
        weak.items = rows ?: @[]; weak.loaded = YES;
        [weak.tableView reloadData];
    });
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.items.count ?: 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (!self.items.count)
        return ZSAdminCell(@"tray.fill", UIColor.systemGrayColor,
            self.loaded ? ZSAdminLoc(@"لا توجد بلاغات", @"No Reports")
                        : ZSAdminLoc(@"جارٍ التحميل…", @"Loading…"), @"");
    NSDictionary *r = self.items[i.row];
    NSString *subtitle = [NSString stringWithFormat:@"%@ · %@ · %@",
        r[@"status"] ?: @"new", r[@"email"] ?: r[@"uid"] ?: @"",
        ZSAdminDateText(r[@"createdAt"])];
    UITableViewCell *cell = ZSAdminCell(@"exclamationmark.bubble.fill",
        UIColor.systemOrangeColor, r[@"title"] ?: @"", subtitle);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)updateReport:(NSDictionary *)report status:(NSString *)status
                note:(NSString *)note {
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"status"] = status ?: report[@"status"] ?: @"new";
    if (note) f[@"adminNote"] = note;
    else if (report[@"adminNote"]) f[@"adminNote"] = report[@"adminNote"];
    __weak typeof(self) weak = self;
    ZSFBWriteDocument([@"reports/" stringByAppendingString:report[@"_id"]],
                      f, @[@"updatedAt"], @YES, ^(BOOL ok, NSString *message) {
        if (!ok)
            ZSAdminAlert(weak, ZSAdminLoc(@"فشل الحفظ", @"Save Failed"),
                         message ?: @"");
        [weak reload];
    });
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (!self.items.count) return;
    NSDictionary *r = self.items[i.row];
    NSString *detail = [NSString stringWithFormat:@"%@\n\n%@ · %@\n%@ · iOS %@ · %@",
        r[@"body"] ?: @"", r[@"category"] ?: @"", r[@"email"] ?: r[@"uid"] ?: @"",
        r[@"deviceModel"] ?: @"", r[@"iosVersion"] ?: @"",
        r[@"appVersion"] ?: @""];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:r[@"title"] ?: @"" message:detail
        preferredStyle:UIAlertControllerStyleActionSheet];
    NSDictionary *statuses = @{
        @"new": ZSAdminLoc(@"جديد", @"New"),
        @"read": ZSAdminLoc(@"تمت قراءته", @"Read"),
        @"resolved": ZSAdminLoc(@"تم الحل", @"Resolved"),
        @"rejected": ZSAdminLoc(@"مرفوض", @"Rejected")};
    __weak typeof(self) weak = self;
    for (NSString *status in @[@"new", @"read", @"resolved", @"rejected"]) {
        [a addAction:[UIAlertAction actionWithTitle:statuses[status]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [weak updateReport:r status:status note:nil];
            }]];
    }
    [a addAction:[UIAlertAction
        actionWithTitle:ZSAdminLoc(@"ملاحظة الإدارة", @"Admin Note")
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            ZSAdminEditField(weak, ZSAdminLoc(@"ملاحظة الإدارة", @"Admin Note"),
                r[@"adminNote"] ?: @"", NO, ^(NSString *note) {
                    [weak updateReport:r status:nil note:note];
                });
        }]];
    [a addAction:[UIAlertAction
        actionWithTitle:ZSAdminLoc(@"حذف البلاغ", @"Delete Report")
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            ZSFBDeleteDocument([@"reports/" stringByAppendingString:r[@"_id"]],
                ^(BOOL ok, NSString *m) { [weak reload]; });
        }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSAdminLoc(@"إلغاء", @"Cancel")
        style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = [t cellForRowAtIndexPath:i];
    [self presentViewController:a animated:YES completion:nil];
}
@end
static UIViewController *ZSAdminReportsController(void) {
    return [[ZSAdminReportsViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}

// MARK: - Users (read-only; no ban UI in this build)
@interface ZSAdminUserDetailViewController : UITableViewController
@property (nonatomic, strong) NSDictionary *user;
@property (nonatomic, strong) NSArray<NSDictionary *> *devices;
@end
@implementation ZSAdminUserDetailViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.user[@"email"] ?: ZSAdminLoc(@"مستخدم", @"User");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.devices = @[];
    NSString *uid = self.user[@"uid"] ?: self.user[@"_id"];
    __weak typeof(self) weak = self;
    ZSFBListDocuments([NSString stringWithFormat:@"users/%@/devices", uid],
        ^(NSArray *rows, NSString *message) {
        // Most recently seen device first; list order from the
        // per-document fetches is otherwise nondeterministic.
        weak.devices = [rows sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSDate *ad = [a[@"lastSeenAt"] isKindOfClass:NSDate.class]
                ? a[@"lastSeenAt"] : NSDate.distantPast;
            NSDate *bd = [b[@"lastSeenAt"] isKindOfClass:NSDate.class]
                ? b[@"lastSeenAt"] : NSDate.distantPast;
            return [bd compare:ad];
        }] ?: @[];
        [weak.tableView reloadData];
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 2; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? 6 : MAX((NSInteger)self.devices.count, 1);
}
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s {
    return s == 0 ? ZSAdminLoc(@"الحساب", @"Account")
                  : ZSAdminLoc(@"الأجهزة", @"Devices");
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    NSDictionary *u = self.user;
    if (i.section == 1) {
        if (!self.devices.count)
            return ZSAdminCell(@"iphone", UIColor.systemGrayColor,
                               ZSAdminLoc(@"لا توجد أجهزة", @"No Devices"), @"");
        NSDictionary *d = self.devices[i.row];
        // Device identity: model, OS version, app version + build,
        // last seen. The client writes exactly these fields
        // (ZSFBTouchDevice); missing values from an old client show
        // as an em dash instead of a misleading blank.
        NSString *model = [d[@"model"] isKindOfClass:NSString.class] &&
                [d[@"model"] length] ? d[@"model"]
            : ZSAdminLoc(@"جهاز", @"Device");
        NSString *subtitle = [NSString stringWithFormat:
            @"iOS %@ · %@ (%@) · %@ %@",
            [d[@"iosVersion"] isKindOfClass:NSString.class] &&
                [d[@"iosVersion"] length] ? d[@"iosVersion"] : @"—",
            [d[@"appVersion"] isKindOfClass:NSString.class] &&
                [d[@"appVersion"] length] ? d[@"appVersion"] : @"—",
            d[@"appBuild"] ?: @"—",
            ZSAdminLoc(@"آخر ظهور", @"Last seen"),
            ZSAdminDateText(d[@"lastSeenAt"])];
        UITableViewCell *cell = ZSAdminCell(@"iphone",
            UIColor.systemPurpleColor, model, subtitle);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSArray *rows = @[
        @[@"person.crop.circle.fill", UIColor.systemBlueColor,
          ZSAdminLoc(@"البريد", @"Email"), u[@"email"] ?: @""],
        @[@"person.fill", UIColor.systemTealColor,
          ZSAdminLoc(@"الاسم", @"Name"), u[@"displayName"] ?: @""],
        @[@"key.fill", UIColor.systemIndigoColor,
          ZSAdminLoc(@"طريقة الدخول", @"Provider"), u[@"provider"] ?: @""],
        @[@"number.circle.fill", UIColor.systemGreenColor,
          ZSAdminLoc(@"آخر بناء", @"Last Build"),
          [NSString stringWithFormat:@"%@ (%@)", u[@"lastVersion"] ?: @"",
              u[@"lastBuild"] ?: @""]],
        @[@"calendar.circle.fill", UIColor.systemOrangeColor,
          ZSAdminLoc(@"أول ظهور", @"First Seen"), ZSAdminDateText(u[@"createdAt"])],
        @[@"clock.fill", UIColor.systemPinkColor,
          ZSAdminLoc(@"آخر ظهور", @"Last Seen"), ZSAdminDateText(u[@"lastSeenAt"])]];
    NSArray *r = rows[i.row];
    UITableViewCell *cell = ZSAdminCell(r[0], r[1], r[2], r[3]);
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
@end

@interface ZSAdminUsersViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic) BOOL loaded;
@end
@implementation ZSAdminUsersViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAdminLoc(@"المستخدمون", @"Users");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    __weak typeof(self) weak = self;
    ZSFBQueryCollection(@"users", nil, nil, nil, @"lastSeenAt", YES, 50,
        ^(NSArray *rows, NSString *message) {
        weak.items = rows ?: @[]; weak.loaded = YES;
        [weak.tableView reloadData];
    });
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.items.count ?: 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (!self.items.count)
        return ZSAdminCell(@"person.2.fill", UIColor.systemGrayColor,
            self.loaded ? ZSAdminLoc(@"لا يوجد مستخدمون", @"No Users")
                        : ZSAdminLoc(@"جارٍ التحميل…", @"Loading…"), @"");
    NSDictionary *u = self.items[i.row];
    NSString *title = [u[@"email"] length] ? u[@"email"]
        : ([u[@"displayName"] length] ? u[@"displayName"]
           : ZSAdminLoc(@"ضيف", @"Guest"));
    NSString *subtitle = [NSString stringWithFormat:@"%@ · %@ (%@) · %@",
        u[@"provider"] ?: @"", u[@"lastVersion"] ?: @"",
        u[@"lastBuild"] ?: @"", ZSAdminDateText(u[@"lastSeenAt"])];
    UITableViewCell *cell = ZSAdminCell(@"person.crop.circle.fill",
        UIColor.systemBlueColor, title, subtitle);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (!self.items.count) return;
    ZSAdminUserDetailViewController *vc =
        [[ZSAdminUserDetailViewController alloc]
            initWithStyle:UITableViewStyleInsetGrouped];
    vc.user = self.items[i.row];
    [self.navigationController pushViewController:vc animated:YES];
}
@end
static UIViewController *ZSAdminUsersController(void) {
    return [[ZSAdminUsersViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}

UIViewController *ZSAdminController(void) {
    return [[ZSAdminViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}

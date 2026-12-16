// ClaudeUsage - menu bar app showing Claude plan usage limits (session / all models / Fable) as three stacked bars
#import <Cocoa/Cocoa.h>

static const NSTimeInterval kRefreshSec = 120;
static const NSTimeInterval kMaxBackoffSec = 1800;   // longest wait after repeated HTTP 429

// UI text: Korean when the preferred language is Korean, English otherwise
static NSString *L(NSString *ko, NSString *en) {
  static BOOL isKo; static dispatch_once_t once;
  dispatch_once(&once, ^{ isKo = [NSLocale.preferredLanguages.firstObject hasPrefix:@"ko"]; });
  return isKo ? ko : en;
}

@interface Row : NSObject
@property NSString *label;
@property NSString *tag;   // S / A / F prefix shown before the percentage
@property BOOL has;
@property double pct;
@property NSDate *reset;
@end
@implementation Row
@end

@interface App : NSObject <NSApplicationDelegate>
@property NSStatusItem *item;
@property NSMenu *menu;
@property NSArray<Row *> *rows;
@property NSString *error;
@property NSDate *lastOK;
@property BOOL loading;
@property NSDate *blockedUntil;   // after HTTP 429: no request before this time (kept across restarts)
@property NSInteger strikes;      // consecutive 429s, for exponential backoff
@end

// Fixed colour per limit: S yellow, A white, F light blue.
// Yellow vs white differs in saturation, so the pair stays apart with red-green colour vision deficiency.
static NSColor *rowColor(NSInteger i) {
  switch (i) {
    case 1:  return [NSColor colorWithSRGBRed:1.00 green:1.00 blue:1.00 alpha:1.0];   // All models: white
    case 2:  return [NSColor colorWithSRGBRed:89/255.0 green:213/255.0 blue:1.00 alpha:1.0];   // Fable: light blue
    default: return [NSColor colorWithSRGBRed:1.00 green:235/255.0 blue:0.00 alpha:1.0];   // Session: yellow
  }
}


static Row *mkRow(NSString *label, NSString *tag) { Row *r = [Row new]; r.label = label; r.tag = tag; return r; }

static NSDate *parseDate(id v) {
  if (![v isKindOfClass:NSString.class]) return nil;
  NSString *s = [(NSString *)v stringByReplacingOccurrencesOfString:@"\\.\\d+" withString:@""
                                                            options:NSRegularExpressionSearch range:NSMakeRange(0, [v length])];
  NSISO8601DateFormatter *f = [NSISO8601DateFormatter new];
  return [f dateFromString:s];
}

static void fill(Row *r, id pct, id reset) {
  if (![pct isKindOfClass:NSNumber.class]) return;
  r.has = YES; r.pct = [pct doubleValue]; r.reset = parseDate(reset);
}

static NSString *readToken(void) {
  NSString *cred = nil;
  @try {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
    t.arguments = @[@"find-generic-password", @"-s", @"Claude Code-credentials", @"-w"];
    NSPipe *p = [NSPipe pipe];
    t.standardOutput = p; t.standardError = [NSPipe pipe];
    if ([t launchAndReturnError:nil]) {
      NSData *d = [p.fileHandleForReading readDataToEndOfFile];
      [t waitUntilExit];
      if (t.terminationStatus == 0) cred = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    }
  } @catch (id e) {}
  if (cred.length == 0) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".claude/.credentials.json"];
    cred = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
  }
  if (cred.length == 0) return nil;
  // The keychain item also holds MCP server tokens (mcpOAuth). Only the claudeAiOauth token is used.
  id json = [NSJSONSerialization JSONObjectWithData:[cred dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  if (![json isKindOfClass:NSDictionary.class]) return nil;
  id oauth = json[@"claudeAiOauth"];
  if (![oauth isKindOfClass:NSDictionary.class]) return nil;
  id tok = oauth[@"accessToken"];
  return ([tok isKindOfClass:NSString.class] && [tok length] > 0) ? tok : nil;
}

@implementation App

- (void)applicationDidFinishLaunching:(NSNotification *)n {
  self.rows = @[mkRow(L(@"세션", @"Session"), @"S"), mkRow(L(@"모든 모델", @"All models"), @"A"), mkRow(@"Fable", @"F")];
  self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
  self.menu = [NSMenu new];
  self.item.menu = self.menu;
  self.error = L(@"불러오는 중…", @"Loading…");
  // Show the last successful result right away, so a restart needs no request to have data
  NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
  id cached = [ud dataForKey:@"lastJSON"] ? [NSJSONSerialization JSONObjectWithData:[ud dataForKey:@"lastJSON"] options:0 error:nil] : nil;
  if ([cached isKindOfClass:NSDictionary.class]) { self.rows = [self rowsFrom:cached]; self.lastOK = [ud objectForKey:@"lastOK"]; self.error = nil; }
  self.blockedUntil = [ud objectForKey:@"blockedUntil"];
  self.strikes = [ud integerForKey:@"strikes"];
  if ([self isBlocked]) self.error = [self blockedMessage];
  [self render];
  [self refresh:nil];
  NSTimer *t = [NSTimer timerWithTimeInterval:kRefreshSec target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
  [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
  [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(refresh:)
                                                         name:NSWorkspaceDidWakeNotification object:nil];
}

- (BOOL)isBlocked { return self.blockedUntil && self.blockedUntil.timeIntervalSinceNow > 0; }

- (NSString *)blockedMessage {
  NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"HH:mm";
  return [NSString stringWithFormat:L(@"요청 제한 (HTTP 429) - %@ 이후 재시도", @"Rate limited (HTTP 429) - retrying after %@"), [df stringFromDate:self.blockedUntil]];
}

// Retry-After is either seconds or an HTTP date
static NSTimeInterval retryAfter(NSHTTPURLResponse *resp) {
  NSString *v = [resp valueForHTTPHeaderField:@"Retry-After"];
  if (v.length == 0) return 0;
  NSScanner *sc = [NSScanner scannerWithString:v]; double secs;
  if ([sc scanDouble:&secs] && sc.isAtEnd) return MAX(0, secs);
  NSDateFormatter *df = [NSDateFormatter new];
  df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  df.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
  NSDate *d = [df dateFromString:v];
  return d ? MAX(0, d.timeIntervalSinceNow) : 0;
}

- (void)refresh:(id)sender {
  if (self.loading) return;
  if ([self isBlocked]) { self.error = [self blockedMessage]; [self render]; return; }   // also covers "Refresh now"
  self.loading = YES;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSString *token = readToken();
    if (!token) { [self finish:nil error:L(@"Claude Code 로그인 정보 없음 (터미널에서 claude 실행 후 /login)", @"No Claude Code login found (run claude in a terminal, then /login)")]; return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.anthropic.com/api/oauth/usage"]];
    req.timeoutInterval = 15;
    [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"oauth-2025-04-20" forHTTPHeaderField:@"anthropic-beta"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    NSURLSession *s = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    [[s dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
      [s finishTasksAndInvalidate];
      if (err) { [self finish:nil error:[L(@"네트워크 오류: ", @"Network error: ") stringByAppendingString:err.localizedDescription]]; return; }
      NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
      id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
      if (code == 429) { [self rateLimited:retryAfter((NSHTTPURLResponse *)resp)]; return; }
      if (code == 401) { [self finish:nil error:L(@"로그인 만료 (HTTP 401) - Claude Code를 한 번 실행하면 갱신됨", @"Login expired (HTTP 401) - run Claude Code once to renew it")]; return; }
      if (code != 200 || ![json isKindOfClass:NSDictionary.class]) {
        [self finish:nil error:[NSString stringWithFormat:L(@"조회 실패 (HTTP %ld)", @"Request failed (HTTP %ld)"), (long)code]]; return;
      }
      [self finish:json error:nil];
    }] resume];
  });
}

// Wait at least as long as the server asks, and back off exponentially on repeated 429s
- (void)rateLimited:(NSTimeInterval)serverWait {
  dispatch_async(dispatch_get_main_queue(), ^{
    self.loading = NO;
    NSTimeInterval backoff = MIN(kMaxBackoffSec, kRefreshSec * pow(2, self.strikes));
    self.strikes += 1;
    self.blockedUntil = [NSDate dateWithTimeIntervalSinceNow:MAX(serverWait, backoff)];
    [NSUserDefaults.standardUserDefaults setObject:self.blockedUntil forKey:@"blockedUntil"];
    [NSUserDefaults.standardUserDefaults setInteger:self.strikes forKey:@"strikes"];
    self.error = [self blockedMessage];
    [self render];
  });
}

- (NSArray<Row *> *)rowsFrom:(NSDictionary *)json {
    Row *ses = mkRow(L(@"세션", @"Session"), @"S"), *all = mkRow(L(@"모든 모델", @"All models"), @"A"), *fab = mkRow(@"Fable", @"F");
    id limits = json[@"limits"];
    if ([limits isKindOfClass:NSArray.class]) {
      for (id l in limits) {
        if (![l isKindOfClass:NSDictionary.class]) continue;
        id kind = l[@"kind"];
        if (![kind isKindOfClass:NSString.class]) continue;
        id pct = [l[@"percent_precise"] isKindOfClass:NSNumber.class] ? l[@"percent_precise"] : l[@"percent"];
        if ([kind isEqual:@"session"] && !ses.has) fill(ses, pct, l[@"resets_at"]);
        else if ([kind isEqual:@"weekly_all"] && !all.has) fill(all, pct, l[@"resets_at"]);
        else if ([kind isEqual:@"weekly_scoped"] && !fab.has) {
          id name = [l valueForKeyPath:@"scope.model.display_name"];
          if ([name isKindOfClass:NSString.class] && [name rangeOfString:@"fable" options:NSCaseInsensitiveSearch].location != NSNotFound)
            fill(fab, pct, l[@"resets_at"]);
        }
      }
    }
    id fh = json[@"five_hour"], sd = json[@"seven_day"];
    if (!ses.has && [fh isKindOfClass:NSDictionary.class]) fill(ses, fh[@"utilization"], fh[@"resets_at"]);
    if (!all.has && [sd isKindOfClass:NSDictionary.class]) fill(all, sd[@"utilization"], sd[@"resets_at"]);
    return @[ses, all, fab];
}

- (void)finish:(NSDictionary *)json error:(NSString *)error {
  NSArray<Row *> *rows = json ? [self rowsFrom:json] : nil;
  dispatch_async(dispatch_get_main_queue(), ^{
    self.loading = NO;
    self.error = error;
    if (rows) {
      self.rows = rows; self.lastOK = [NSDate date];
      NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
      NSData *d = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
      if (d) [ud setObject:d forKey:@"lastJSON"];
      [ud setObject:self.lastOK forKey:@"lastOK"];
      self.strikes = 0; self.blockedUntil = nil;
      [ud removeObjectForKey:@"blockedUntil"]; [ud removeObjectForKey:@"strikes"];
    }
    [self render];
  });
}

// Row with the highest usage (first one wins on a tie; Session when there is no data)
- (NSInteger)hotIndex {
  NSInteger best = 0; double max = -1;
  for (NSInteger i = 0; i < (NSInteger)self.rows.count; i++) {
    Row *r = self.rows[i];
    if (r.has && r.pct > max) { max = r.pct; best = i; }
  }
  return best;
}

- (NSImage *)barImage {
  NSArray<Row *> *rows = self.rows;
  CGFloat W = 46, H = 18, gap = 2, x0 = 1, bw = W - 2;
  return [NSImage imageWithSize:NSMakeSize(W, H) flipped:NO drawingHandler:^BOOL(NSRect rect) {
    CGFloat bh = 4;              // all three bars share the same thickness
    CGFloat total = 3 * bh + 2 * gap;
    CGFloat y = H - (H - total) / 2;
    for (int i = 0; i < 3; i++) {
      y -= bh;
      [[NSColor.labelColor colorWithAlphaComponent:0.22] set];
      [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x0, y, bw, bh) xRadius:1.5 yRadius:1.5] fill];
      Row *r = rows[i];
      if (r.has && r.pct > 0) {
        CGFloat w = MAX(2, bw * MIN(100, r.pct) / 100);
        [rowColor(i) set];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x0, y, w, bh) xRadius:1.5 yRadius:1.5] fill];
      }
      y -= gap;
    }
    return YES;
  }];
}

- (NSString *)rowText:(Row *)r {
  int n = 20, f = r.has ? (int)MAX(0, MIN(n, lround(r.pct / 100 * n))) : 0;
  NSMutableString *bar = [NSMutableString string];
  for (int i = 0; i < n; i++) [bar appendString:(i < f ? @"█" : @"░")];
  if (!r.has) return [NSString stringWithFormat:@"%@ %@    –  %@ · %@", bar, r.tag, r.label, L(@"데이터 없음", @"no data")];
  NSString *reset = @"";
  if (r.reset) {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = [NSCalendar.currentCalendar isDateInToday:r.reset] ? @"HH:mm" : @"M/d HH:mm";
    reset = [NSString stringWithFormat:@" · %@ %@", L(@"리셋", @"resets"), [df stringFromDate:r.reset]];
  }
  return [NSString stringWithFormat:@"%@ %@ %3ld%%  %@%@", bar, r.tag, lround(r.pct), r.label, reset];
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action mono:(BOOL)mono {
  NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:action ?: @selector(noop:) keyEquivalent:@""];
  it.target = self;
  if (mono) it.attributedTitle = [[NSAttributedString alloc] initWithString:title
      attributes:@{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular]}];
  [self.menu addItem:it];
  return it;
}

- (void)render {
  NSStatusBarButton *b = self.item.button;
  b.image = [self barImage];
  b.imagePosition = NSImageLeft;
  NSInteger sel = [self hotIndex];
  Row *s = self.rows[sel];
  NSString *t = s.has ? [NSString stringWithFormat:@" %@-%ld%%", s.tag, lround(s.pct)] : (self.error ? @" ⚠︎" : @" –");
  if (self.error && s.has) t = [t stringByAppendingString:@" ⚠︎"];
  b.attributedTitle = [[NSAttributedString alloc] initWithString:t attributes:@{
    NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightBold],
    NSForegroundColorAttributeName: rowColor(sel)}];
  NSMutableArray *tips = [NSMutableArray array];
  for (Row *r in self.rows) [tips addObject:[NSString stringWithFormat:@"%@ %@ %@", r.tag, r.label, r.has ? [NSString stringWithFormat:@"%ld%%", lround(r.pct)] : @"–"]];
  b.toolTip = [tips componentsJoinedByString:@"  |  "];

  [self.menu removeAllItems];
  if (self.error) { [self addItem:[@"⚠︎ " stringByAppendingString:self.error] action:NULL mono:NO]; [self.menu addItem:NSMenuItem.separatorItem]; }
  for (NSInteger i = 0; i < 3; i++) {
    NSMenuItem *it = [self addItem:[self rowText:self.rows[i]] action:NULL mono:YES];
    it.state = (i == sel) ? NSControlStateValueOn : NSControlStateValueOff;
  }
  [self.menu addItem:NSMenuItem.separatorItem];
  NSString *last = L(@"마지막 갱신 –", @"Last updated –");
  if (self.lastOK) { NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"HH:mm"; last = [NSString stringWithFormat:L(@"마지막 갱신 %@ (2분마다 자동)", @"Last updated %@ (auto every 2 min)"), [df stringFromDate:self.lastOK]]; }
  [self addItem:last action:NULL mono:NO];
  [self addItem:L(@"지금 새로고침", @"Refresh now") action:@selector(refresh:) mono:NO];
  [self addItem:L(@"사용량 페이지 열기", @"Open usage page") action:@selector(openPage:) mono:NO];
  [self.menu addItem:NSMenuItem.separatorItem];
  [self.menu addItemWithTitle:L(@"종료", @"Quit") action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)noop:(id)s {}
- (void)openPage:(id)s { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://claude.ai/settings/usage"]]; }
@end

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSApplication *app = NSApplication.sharedApplication;
    static App *delegate; delegate = [App new];
    app.delegate = delegate;
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [app run];
  }
  return 0;
}

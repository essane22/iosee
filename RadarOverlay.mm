//
//  RadarOverlay.mm —— ESP 悬浮球 + 绘制层（UIKit 实现）
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// ==================== 数据 ====================
typedef struct {
    float sx, sy;               // 屏幕坐标
    float w, h;                 // 方框尺寸
    float dist;                 // 距离（米）
    float hp, maxhp;
    int   team;                 // 0=敌人 1=队友 2=自己
    bool  isAI;
    bool  visible;
    bool  hasBones;
    char  name[32];
    float head[2], neck[2], chest[2], pelvis[2];
    float lsh[2], rsh[2], lel[2], rel[2], lha[2], rha[2];
    float lkn[2], rkn[2], lfo[2], rfo[2];
} PlayerESP;

#define MAX_PLAYERS 64

static PlayerESP g_players[MAX_PLAYERS];
static int g_playerCount = 0;
static int g_aiCount = 0;
static bool g_hasWorld = false;

// ==================== 开关 ====================
static BOOL g_masterOn  = NO;
static BOOL g_showBox   = YES;
static BOOL g_showBones = YES;
static BOOL g_showDist  = YES;
static BOOL g_showHP    = YES;
static BOOL g_showName  = YES;
static BOOL g_showCount = YES;

// ==================== 绘制层 ====================
@interface ESPDrawView : UIView
@end

static void drawLine(CGContextRef ctx, float x1, float y1, float x2, float y2) {
    CGContextMoveToPoint(ctx, x1, y1);
    CGContextAddLineToPoint(ctx, x2, y2);
    CGContextStrokePath(ctx);
}

static void drawText(NSString *s, CGPoint p, UIColor *c, CGFloat size) {
    NSDictionary *attr = @{
        NSFontAttributeName: [UIFont boldSystemFontOfSize:size],
        NSForegroundColorAttributeName: c
    };
    [s drawAtPoint:p withAttributes:attr];
}

@implementation ESPDrawView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.clearsContextBeforeDrawing = YES;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    if (!g_masterOn) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGContextSetLineWidth(ctx, 1.5);

    for (int i = 0; i < g_playerCount; i++) {
        PlayerESP *p = &g_players[i];
        if (!p->visible) continue;

        UIColor *col = (p->team == 1) ? [UIColor colorWithRed:0 green:1 blue:0.3 alpha:0.95]
                     : (p->isAI ? [UIColor colorWithRed:1 green:0.9 blue:0.2 alpha:0.95]
                                : [UIColor colorWithRed:1 green:0.15 blue:0.15 alpha:0.95]);
        CGContextSetStrokeColorWithColor(ctx, col.CGColor);
        CGContextSetFillColorWithColor(ctx, col.CGColor);

        // ---- 方框 ----
        if (g_showBox && p->w > 1 && p->h > 1) {
            CGRect r = CGRectMake(p->sx - p->w/2, p->sy - p->h, p->w, p->h);
            CGContextStrokeRect(ctx, r);
        }

        // ---- 骨骼 ----
        if (g_showBones && p->hasBones) {
            CGContextBeginPath(ctx);
            drawLine(ctx, p->head[0], p->head[1], p->neck[0], p->neck[1]);
            drawLine(ctx, p->neck[0], p->neck[1], p->chest[0], p->chest[1]);
            drawLine(ctx, p->chest[0], p->chest[1], p->pelvis[0], p->pelvis[1]);
            drawLine(ctx, p->neck[0], p->neck[1], p->lsh[0], p->lsh[1]);
            drawLine(ctx, p->neck[0], p->neck[1], p->rsh[0], p->rsh[1]);
            drawLine(ctx, p->lsh[0], p->lsh[1], p->lel[0], p->lel[1]);
            drawLine(ctx, p->lel[0], p->lel[1], p->lha[0], p->lha[1]);
            drawLine(ctx, p->rsh[0], p->rsh[1], p->rel[0], p->rel[1]);
            drawLine(ctx, p->rel[0], p->rel[1], p->rha[0], p->rha[1]);
            drawLine(ctx, p->pelvis[0], p->pelvis[1], p->lkn[0], p->lkn[1]);
            drawLine(ctx, p->lkn[0], p->lkn[1], p->lfo[0], p->lfo[1]);
            drawLine(ctx, p->pelvis[0], p->pelvis[1], p->rkn[0], p->rkn[1]);
            drawLine(ctx, p->rkn[0], p->rkn[1], p->rfo[0], p->rfo[1]);
        }

        // ---- 血条（框左侧）----
        if (g_showHP && p->maxhp > 0) {
            CGFloat bx = p->sx - p->w/2 - 5;
            CGFloat by = p->sy - p->h;
            CGFloat bh = p->h;
            CGFloat ratio = MAX(0.f, MIN(1.f, p->hp / p->maxhp));
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0 alpha:0.55].CGColor);
            CGContextFillRect(ctx, CGRectMake(bx, by, 3, bh));
            UIColor *hpCol = ratio > 0.6 ? [UIColor systemGreenColor]
                           : (ratio > 0.3 ? [UIColor systemYellowColor] : [UIColor systemRedColor]);
            CGContextSetFillColorWithColor(ctx, hpCol.CGColor);
            CGContextFillRect(ctx, CGRectMake(bx, by + bh * (1 - ratio), 3, bh * ratio));
        }

        // ---- 名字 ----
        if (g_showName && p->name[0]) {
            NSString *nm = [NSString stringWithUTF8String:p->name];
            CGFloat tw = nm.length * 8.0;
            drawText(nm, CGPointMake(p->sx - tw/2, p->sy - p->h - 17), col, 12);
        }

        // ---- 距离 ----
        if (g_showDist) {
            NSString *ds = [NSString stringWithFormat:@"%dm", (int)p->dist];
            drawText(ds, CGPointMake(p->sx - 12, p->sy + 3), col, 11);
        }
    }

    // ---- 人数（左上角）----
    if (g_showCount) {
        NSString *cs = [NSString stringWithFormat:@"玩家 %d   人机 %d",
                        g_playerCount, g_aiCount];
        drawText(cs, CGPointMake(20, 60), [UIColor whiteColor], 15);
    }
}

@end

// ==================== 悬浮球 + 面板 ====================
@interface RadarBall : UIButton
@end

static RadarBall *g_ball = nil;
static UIView *g_panel = nil;
static ESPDrawView *g_draw = nil;
static UIWindow *g_window = nil;

static UISwitch *makeSwitch(NSString *title, BOOL on, SEL act, id target) {
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
    sw.on = on;
    [sw addTarget:target action:act forControlEvents:UIControlEventValueChanged];
    return sw;
}

@implementation RadarBall

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self setTitle:@"R" forState:UIControlStateNormal];
        self.titleLabel.font = [UIFont boldSystemFontOfSize:20];
        self.backgroundColor = [UIColor colorWithRed:0.1 green:0.5 blue:1 alpha:0.85];
        [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderWidth = 2;
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.clipsToBounds = YES;

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
        [self addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
    }
    return self;
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIView *sup = self.superview;
    CGPoint t = [g translationInView:sup];
    CGPoint c = self.center;
    c.x += t.x;
    c.y += t.y;
    c.x = MAX(30, MIN(sup.bounds.size.width - 30, c.x));
    c.y = MAX(30, MIN(sup.bounds.size.height - 30, c.y));
    self.center = c;
    [g setTranslation:CGPointZero inView:sup];
}

- (void)tap {
    BOOL show = g_panel.hidden;
    g_panel.hidden = !show;
    if (show) {
        g_panel.center = CGPointMake(self.center.x + 90,
                                     MIN(g_window.bounds.size.height - 140, self.center.y + 120));
    }
}

@end

// ==================== 面板控制器 ====================
@interface RadarPanelVC : UIViewController
@end

@implementation RadarPanelVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 230, 340)];
    box.backgroundColor = [UIColor colorWithRed:0.06 green:0.06 blue:0.09 alpha:0.92];
    box.layer.cornerRadius = 14;
    box.layer.borderWidth = 1;
    box.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    [self.view addSubview:box];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, 200, 24)];
    title.text = @"ESP";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:17];
    [box addSubview:title];

    NSArray *titles = @[@"总开关", @"方框", @"骨骼", @"距离", @"血量", @"名字", @"人数"];
    NSArray *vals = @[@(g_masterOn), @(g_showBox), @(g_showBones), @(g_showDist),
                      @(g_showHP), @(g_showName), @(g_showCount)];
    SEL acts[7] = { @selector(t0:), @selector(t1:), @selector(t2:), @selector(t3:),
                    @selector(t4:), @selector(t5:), @selector(t6:) };

    for (int i = 0; i < 7; i++) {
        CGFloat y = 44 + i * 40;
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(16, y, 130, 30)];
        lb.text = titles[i];
        lb.textColor = [UIColor whiteColor];
        lb.font = [UIFont systemFontOfSize:15];
        [box addSubview:lb];

        UISwitch *sw = makeSwitch(titles[i], [vals[i] boolValue], acts[i], self);
        sw.frame = CGRectMake(150, y, 51, 31);
        sw.transform = CGAffineTransformMakeScale(0.8, 0.8);
        sw.tag = 100 + i;
        [box addSubview:sw];
    }
}

- (void)t0:(UISwitch *)s { g_masterOn = s.isOn; }
- (void)t1:(UISwitch *)s { g_showBox = s.isOn; }
- (void)t2:(UISwitch *)s { g_showBones = s.isOn; }
- (void)t3:(UISwitch *)s { g_showDist = s.isOn; }
- (void)t4:(UISwitch *)s { g_showHP = s.isOn; }
- (void)t5:(UISwitch *)s { g_showName = s.isOn; }
- (void)t6:(UISwitch *)s { g_showCount = s.isOn; }

@end

// ==================== 安装 ====================
static void install_overlay(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
        if (!scene) return;

        g_window = [[UIWindow alloc] initWithWindowScene:scene];
        g_window.frame = scene.coordinateSpace.bounds;
        g_window.windowLevel = UIWindowLevelAlert + 100;
        g_window.backgroundColor = [UIColor clearColor];
        g_window.rootViewController = [[RadarPanelVC alloc] init];
        g_window.hidden = NO;

        CGRect b = g_window.bounds;

        g_draw = [[ESPDrawView alloc] initWithFrame:b];
        [g_window addSubview:g_draw];

        g_panel = g_window.rootViewController.view;
        g_panel.frame = b;
        g_panel.hidden = YES;

        CGFloat bs = 54;
        g_ball = [[RadarBall alloc] initWithFrame:CGRectMake(b.size.width - bs - 24, 120, bs, bs)];
        [g_window addSubview:g_ball];

        // 30Hz 重绘
        [NSTimer scheduledTimerWithTimeInterval:1.0/30.0 repeats:YES block:^(NSTimer *t) {
            [g_draw setNeedsDisplay];
        }];
    });
}

// ==================== 对外接口 ====================
extern "C" void RadarOverlayInstall(void) {
    install_overlay();
}

extern "C" void RadarOverlayUpdate(const PlayerESP *list, int count, int aiCount) {
    if (count > MAX_PLAYERS) count = MAX_PLAYERS;
    memcpy(g_players, list, sizeof(PlayerESP) * count);
    g_playerCount = count;
    g_aiCount = aiCount;
}

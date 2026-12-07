#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <string.h>
#include <cmath>
#include <vector>
#include "fishhook.h"

// ============================================================================
// 1. CẤU HÌNH OFFSET UE4 (DELTA FORCE GARENA - CẬP NHẬT THEO TỪNG BẢN VÁ)
// ============================================================================
namespace Offsets {
    constexpr uintptr_t GWorld              = 0x09A4B210;
    constexpr uintptr_t GNames              = 0x09812400;

    // UWorld & ULevel
    constexpr uintptr_t PersistentLevel     = 0x30;
    constexpr uintptr_t OwningGameInstance  = 0x180;
    constexpr uintptr_t ActorsArray         = 0x98;
    constexpr uintptr_t ActorsCount         = 0xA0;

    // UGameInstance & APlayerController
    constexpr uintptr_t LocalPlayers        = 0x38;
    constexpr uintptr_t PlayerController    = 0x30;
    constexpr uintptr_t AcknowledgedPawn    = 0x2A0;
    constexpr uintptr_t PlayerCameraManager = 0x2B8;
    constexpr uintptr_t CameraCachePrivate  = 0x1AF0;
    constexpr uintptr_t ViewTarget          = 0x0E90; // AActor* Target đang được camera theo dõi

    // AActor & Character
    constexpr uintptr_t RootComponent       = 0x130;
    constexpr uintptr_t RelativeLocation    = 0x11C;
    constexpr uintptr_t PlayerState         = 0x240;
    constexpr uintptr_t TeamID              = 0x3C8;
    constexpr uintptr_t Health              = 0x890;
    constexpr uintptr_t MaxHealth           = 0x894;
    constexpr uintptr_t bIsSpectator        = 0x22A;
}

// ============================================================================
// 2. LỚP BẢO VỆ DYLD CLOAKING (ẨN THƯ VIỆN KHỎI QUÉT ANOGS / ACE)
// ============================================================================
static uint32_t (*orig_dyld_image_count)(void) = NULL;
static const char* (*orig_dyld_get_image_name)(uint32_t image_index) = NULL;

static std::vector<uint32_t> gCleanImageIndices;
static bool gDyldCloaked = false;

static bool IsBlockedImageName(const char *name) {
    if (!name) return false;
    return (strstr(name, "libAudioDSP") != NULL ||
            strstr(name, "DeltaForceESP") != NULL ||
            strstr(name, "ESign") != NULL ||
            strstr(name, "Substrate") != NULL ||
            strstr(name, "ellekit") != NULL ||
            strstr(name, "TweakInject") != NULL);
}

static void RebuildCleanImageMap() {
    if (!orig_dyld_image_count || !orig_dyld_get_image_name) return;
    gCleanImageIndices.clear();
    uint32_t total = orig_dyld_image_count();
    for (uint32_t i = 0; i < total; i++) {
        const char *imgName = orig_dyld_get_image_name(i);
        if (!IsBlockedImageName(imgName)) {
            gCleanImageIndices.push_back(i);
        }
    }
}

static uint32_t hooked_dyld_image_count(void) {
    if (gCleanImageIndices.empty()) {
        RebuildCleanImageMap();
    }
    return (uint32_t)gCleanImageIndices.size();
}

static const char* hooked_dyld_get_image_name(uint32_t image_index) {
    if (gCleanImageIndices.empty()) {
        RebuildCleanImageMap();
    }
    if (image_index < gCleanImageIndices.size()) {
        return orig_dyld_get_image_name(gCleanImageIndices[image_index]);
    }
    return NULL;
}

static void ActivateDyldCloaking() {
    if (gDyldCloaked) return;
    struct rebinding rebindings[] = {
        { "_dyld_image_count", (void *)hooked_dyld_image_count, (void **)&orig_dyld_image_count },
        { "_dyld_get_image_name", (void *)hooked_dyld_get_image_name, (void **)&orig_dyld_get_image_name }
    };
    rebind_symbols(rebindings, 2);
    RebuildCleanImageMap();
    gDyldCloaked = true;
}

// ============================================================================
// 3. ĐỌC BỘ NHỚ CHỈ ĐỌC (ZERO MEMORY-WRITE & CHỐNG CRASH BUGLY)
// ============================================================================
template <typename T>
static inline bool SafeRead(uintptr_t address, T &outValue) {
    if (address < 0x100000000ULL || address > 0xFFFFFFFFFULL) return false;
    vm_size_t bytesRead = 0;
    kern_return_t kr = vm_read_overwrite(
        mach_task_self(),
        (vm_address_t)address,
        sizeof(T),
        (vm_address_t)&outValue,
        &bytesRead
    );
    return (kr == KERN_SUCCESS && bytesRead == sizeof(T));
}

struct FVector {
    float X, Y, Z;
    float DistanceTo(const FVector &other) const {
        float dx = X - other.X;
        float dy = Y - other.Y;
        float dz = Z - other.Z;
        return std::sqrt(dx * dx + dy * dy + dz * dz) / 100.0f;
    }
};

struct FRotator {
    float Pitch, Yaw, Roll;
};

struct FMinimalViewInfo {
    FVector Location;
    FRotator Rotation;
    float FOV;
};

static bool WorldToScreen(const FVector &worldLoc, const FMinimalViewInfo &cam, CGSize screenSize, CGPoint &screenOut) {
    float radPitch = cam.Rotation.Pitch * (M_PI / 180.0f);
    float radYaw   = cam.Rotation.Yaw   * (M_PI / 180.0f);
    float radRoll  = cam.Rotation.Roll  * (M_PI / 180.0f);

    float SP = sinf(radPitch), CP = cosf(radPitch);
    float SY = sinf(radYaw),   CY = cosf(radYaw);
    float SR = sinf(radRoll),  CR = cosf(radRoll);

    FVector axisX = { CP * CY, CP * SY, SP };
    FVector axisY = { SR * SP * CY - CR * SY, SR * SP * SY + CR * CY, -SR * CP };
    FVector axisZ = { -(CR * SP * CY + SR * SY), CY * SR - CR * SP * SY, CR * CP };

    FVector delta = { worldLoc.X - cam.Location.X, worldLoc.Y - cam.Location.Y, worldLoc.Z - cam.Location.Z };
    FVector transformed = {
        delta.X * axisY.X + delta.Y * axisY.Y + delta.Z * axisY.Z,
        delta.X * axisZ.X + delta.Y * axisZ.Y + delta.Z * axisZ.Z,
        delta.X * axisX.X + delta.Y * axisX.Y + delta.Z * axisX.Z
    };

    if (transformed.Z < 1.0f) return false;

    float screenCenterX = screenSize.width * 0.5f;
    float screenCenterY = screenSize.height * 0.5f;
    float fovTan = tanf(cam.FOV * (M_PI / 360.0f));

    screenOut.x = screenCenterX + transformed.X * (screenCenterX / fovTan) / transformed.Z;
    screenOut.y = screenCenterY - transformed.Y * (screenCenterX / fovTan) / transformed.Z;

    return (screenOut.x >= -60.0 && screenOut.x <= screenSize.width + 60.0 &&
            screenOut.y >= -60.0 && screenOut.y <= screenSize.height + 60.0);
}

// ============================================================================
// 4. LỚP PHỦ ESP + CẢNH BÁO THEO DÕI (SPECTATOR ALERT & AUTO-PANIC)
// ============================================================================
@interface DFESPOverlayWindow : UIWindow
@property (nonatomic, strong) CAShapeLayer *boxLayer;
@property (nonatomic, strong) CAShapeLayer *healthLayer;
@property (nonatomic, strong) CAShapeLayer *snaplineLayer;
@property (nonatomic, strong) CADisplayLink *displayLink;

@property (nonatomic, assign) BOOL masterEspEnabled;
@property (nonatomic, assign) BOOL boxEnabled;
@property (nonatomic, assign) BOOL healthEnabled;
@property (nonatomic, assign) BOOL snaplineEnabled;
@property (nonatomic, assign) BOOL autoPanicEnabled;
@property (nonatomic, assign) float maxDistance;

@property (nonatomic, assign) int spectatorCount;
@property (nonatomic, assign) int riskScore;
@property (nonatomic, assign) BOOL panicTriggered;
@property (nonatomic, assign) NSTimeInterval spectatorLingerTime;
@property (nonatomic, copy) void (^onTelemetryUpdated)(int spectators, int risk, BOOL panicked);
@end

@implementation DFESPOverlayWindow

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.windowLevel = UIWindowLevelAlert + 5;
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO; // Chạm xuyên hoàn toàn vào game
        self.hidden = NO;

        _masterEspEnabled = YES;
        _boxEnabled = YES;
        _healthEnabled = YES;
        _snaplineEnabled = NO;
        _autoPanicEnabled = YES;
        _maxDistance = 300.0f;

        _boxLayer = [CAShapeLayer layer];
        _boxLayer.strokeColor = [UIColor colorWithRed:1.0 green:0.24 blue:0.24 alpha:0.92].CGColor;
        _boxLayer.fillColor = [UIColor colorWithRed:1.0 green:0.2 blue:0.2 alpha:0.06].CGColor;
        _boxLayer.lineWidth = 1.4;
        [self.layer addSublayer:_boxLayer];

        _healthLayer = [CAShapeLayer layer];
        _healthLayer.strokeColor = [UIColor colorWithRed:0.12 green:0.95 blue:0.48 alpha:0.95].CGColor;
        _healthLayer.fillColor = [UIColor clearColor].CGColor;
        _healthLayer.lineWidth = 2.4;
        [self.layer addSublayer:_healthLayer];

        _snaplineLayer = [CAShapeLayer layer];
        _snaplineLayer.strokeColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.15 alpha:0.55].CGColor;
        _snaplineLayer.fillColor = [UIColor clearColor].CGColor;
        _snaplineLayer.lineWidth = 1.0;
        [self.layer addSublayer:_snaplineLayer];

        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(renderFrame)];
        _displayLink.preferredFramesPerSecond = 60;
        [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)clearAllLayers {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.boxLayer.path = nil;
    self.healthLayer.path = nil;
    self.snaplineLayer.path = nil;
    [CATransaction commit];
}

- (void)renderFrame {
    if (!self.masterEspEnabled) {
        [self clearAllLayers];
        return;
    }

    uintptr_t baseAddr = (uintptr_t)_dyld_get_image_header(0);
    if (!baseAddr) return;

    uintptr_t uWorld = 0;
    if (!SafeRead(baseAddr + Offsets::GWorld, uWorld) || !uWorld) {
        [self clearAllLayers];
        return;
    }

    uintptr_t persistentLevel = 0, gameInstance = 0;
    if (!SafeRead(uWorld + Offsets::PersistentLevel, persistentLevel) || !persistentLevel) return;
    if (!SafeRead(uWorld + Offsets::OwningGameInstance, gameInstance) || !gameInstance) return;

    uintptr_t localPlayers = 0, localPlayer = 0, playerController = 0, localPawn = 0, cameraManager = 0;
    SafeRead(gameInstance + Offsets::LocalPlayers, localPlayers);
    SafeRead(localPlayers, localPlayer);
    SafeRead(localPlayer + Offsets::PlayerController, playerController);
    SafeRead(playerController + Offsets::AcknowledgedPawn, localPawn);
    SafeRead(playerController + Offsets::PlayerCameraManager, cameraManager);

    if (!cameraManager || !localPawn) {
        [self clearAllLayers];
        return;
    }

    FMinimalViewInfo camPOV;
    if (!SafeRead(cameraManager + Offsets::CameraCachePrivate + 0x10, camPOV)) return;

    int localTeam = 0;
    uintptr_t localState = 0;
    if (SafeRead(localPawn + Offsets::PlayerState, localState) && localState) {
        SafeRead(localState + Offsets::TeamID, localTeam);
    }

    uintptr_t actorsPtr = 0;
    int actorsCount = 0;
    SafeRead(persistentLevel + Offsets::ActorsArray, actorsPtr);
    SafeRead(persistentLevel + Offsets::ActorsCount, actorsCount);

    if (!actorsPtr || actorsCount <= 0 || actorsCount > 2048) return;

    // Quét danh sách Spectator đang gắn góc nhìn vào LocalPawn
    int detectedSpectators = 0;
    for (int i = 0; i < actorsCount; i++) {
        uintptr_t actor = 0;
        if (!SafeRead(actorsPtr + i * sizeof(uintptr_t), actor) || !actor || actor == playerController) continue;
        uintptr_t otherCam = 0;
        if (SafeRead(actor + Offsets::PlayerCameraManager, otherCam) && otherCam) {
            uintptr_t viewTargetActor = 0;
            if (SafeRead(otherCam + Offsets::ViewTarget, viewTargetActor) && viewTargetActor == localPawn) {
                detectedSpectators++;
            }
        }
    }

    self.spectatorCount = detectedSpectators;
    if (detectedSpectators > 0) {
        self.spectatorLingerTime += (1.0 / 60.0);
    } else {
        self.spectatorLingerTime = fmax(0.0, self.spectatorLingerTime - (0.5 / 60.0));
    }

    int computedRisk = (int)fmin(100.0, detectedSpectators * 35.0 + self.spectatorLingerTime * 3.0);
    self.riskScore = computedRisk;

    BOOL shouldPanic = self.autoPanicEnabled && (detectedSpectators > 0 || computedRisk >= 75);
    self.panicTriggered = shouldPanic;

    if (self.onTelemetryUpdated) {
        self.onTelemetryUpdated(detectedSpectators, computedRisk, shouldPanic);
    }

    if (shouldPanic) {
        [self clearAllLayers];
        return;
    }

    UIBezierPath *boxPath  = [UIBezierPath bezierPath];
    UIBezierPath *hpPath   = [UIBezierPath bezierPath];
    UIBezierPath *linePath = [UIBezierPath bezierPath];
    CGSize screenSize = self.bounds.size;

    for (int i = 0; i < actorsCount; i++) {
        uintptr_t actor = 0;
        if (!SafeRead(actorsPtr + i * sizeof(uintptr_t), actor) || !actor || actor == localPawn) continue;

        float health = 0.0f, maxHealth = 100.0f;
        if (!SafeRead(actor + Offsets::Health, health) || health <= 0.1f || health > 1000.0f) continue;
        SafeRead(actor + Offsets::MaxHealth, maxHealth);
        if (maxHealth <= 0.0f) maxHealth = 100.0f;

        uintptr_t actorState = 0;
        int actorTeam = -1;
        if (SafeRead(actor + Offsets::PlayerState, actorState) && actorState) {
            SafeRead(actorState + Offsets::TeamID, actorTeam);
            if (actorTeam == localTeam && localTeam != 0) continue;
        }

        uintptr_t rootComp = 0;
        if (!SafeRead(actor + Offsets::RootComponent, rootComp) || !rootComp) continue;

        FVector footPos;
        if (!SafeRead(rootComp + Offsets::RelativeLocation, footPos)) continue;
        footPos.Z -= 88.0f;

        float dist = camPOV.Location.DistanceTo(footPos);
        if (dist > self.maxDistance || dist < 1.0f) continue;

        FVector headPos = { footPos.X, footPos.Y, footPos.Z + 178.0f };
        CGPoint head2D, foot2D;
        if (WorldToScreen(headPos, camPOV, screenSize, head2D) &&
            WorldToScreen(footPos, camPOV, screenSize, foot2D)) {

            float boxH = fabs(foot2D.y - head2D.y);
            float boxW = boxH * 0.52f;
            float leftX = head2D.x - boxW * 0.5f;

            if (self.boxEnabled) {
                [boxPath appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(leftX, head2D.y, boxW, boxH)]];
            }
            if (self.healthEnabled) {
                float hpRatio = fminf(fmaxf(health / maxHealth, 0.0f), 1.0f);
                float barH = boxH * hpRatio;
                [hpPath moveToPoint:CGPointMake(leftX - 4.0f, foot2D.y)];
                [hpPath addLineToPoint:CGPointMake(leftX - 4.0f, foot2D.y - barH)];
            }
            if (self.snaplineEnabled) {
                [linePath moveToPoint:CGPointMake(screenSize.width * 0.5f, 0.0f)];
                [linePath addLineToPoint:CGPointMake(head2D.x, head2D.y)];
            }
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.boxLayer.path = boxPath.CGPath;
    self.healthLayer.path = hpPath.CGPath;
    self.snaplineLayer.path = linePath.CGPath;
    [CATransaction commit];
}

@end

// ============================================================================
// 5. MENU NỔI TRỰC QUAN + CỬ CHỈ CHẠM ĐÚP 3 NGÓN ẨN TOÀN BỘ HUD
// ============================================================================
@interface DFMenuHUDWindow : UIWindow
@property (nonatomic, weak) DFESPOverlayWindow *espOverlay;
@property (nonatomic, strong) UIButton *floatingPill;
@property (nonatomic, strong) UIView *menuCard;
@property (nonatomic, strong) UILabel *statusBanner;
@property (nonatomic, strong) UILabel *distLabel;
@end

@implementation DFMenuHUDWindow

- (instancetype)initWithFrame:(CGRect)frame overlay:(DFESPOverlayWindow *)overlay {
    self = [super initWithFrame:frame];
    if (self) {
        self.windowLevel = UIWindowLevelAlert + 20;
        self.backgroundColor = [UIColor clearColor];
        self.hidden = NO;
        _espOverlay = overlay;
        [self buildUI];
    }
    return self;
}

// Chỉ nhận chạm trên nút nổi hoặc thẻ menu, vùng trống xuyên qua xuống game
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}

- (void)buildUI {
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    self.rootViewController = vc;

    // Thanh trạng thái cảnh báo theo dõi ở mép trên giữa màn hình
    CGFloat screenW = self.bounds.size.width;
    _statusBanner = [[UILabel alloc] initWithFrame:CGRectMake((screenW - 230) * 0.5, 10, 230, 24)];
    _statusBanner.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.68];
    _statusBanner.layer.cornerRadius = 12;
    _statusBanner.layer.masksToBounds = YES;
    _statusBanner.layer.borderWidth = 1.0;
    _statusBanner.layer.borderColor = [UIColor colorWithRed:0.15 green:0.9 blue:0.45 alpha:0.6].CGColor;
    _statusBanner.textColor = [UIColor colorWithRed:0.2 green:0.95 blue:0.5 alpha:1.0];
    _statusBanner.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    _statusBanner.textAlignment = NSTextAlignmentCenter;
    _statusBanner.text = @"SAFE • SPECTATORS: 0 • RISK: 0%";
    [vc.view addSubview:_statusBanner];

    // Nút tròn nổi DF có thể kéo thả quanh màn hình
    _floatingPill = [UIButton buttonWithType:UIButtonTypeCustom];
    _floatingPill.frame = CGRectMake(24, 64, 46, 46);
    _floatingPill.backgroundColor = [[UIColor colorWithRed:0.08 green:0.10 blue:0.13 alpha:0.92] colorWithAlphaComponent:0.92];
    _floatingPill.layer.cornerRadius = 23;
    _floatingPill.layer.borderWidth = 1.5;
    _floatingPill.layer.borderColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.48 alpha:0.9].CGColor;
    [_floatingPill setTitle:@"DF" forState:UIControlStateNormal];
    [_floatingPill setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _floatingPill.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightHeavy];
    [_floatingPill addTarget:self action:@selector(toggleMenuCard) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *panPill = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [_floatingPill addGestureRecognizer:panPill];
    [vc.view addSubview:_floatingPill];

    // Bảng điều khiển chức năng
    _menuCard = [[UIView alloc] initWithFrame:CGRectMake(24, 118, 256, 265)];
    _menuCard.backgroundColor = [UIColor colorWithRed:0.07 green:0.09 blue:0.12 alpha:0.94];
    _menuCard.layer.cornerRadius = 14;
    _menuCard.layer.borderWidth = 1.0;
    _menuCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    _menuCard.hidden = YES;

    UIPanGestureRecognizer *panCard = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleCardPan:)];
    [_menuCard addGestureRecognizer:panCard];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, 190, 22)];
    title.text = @"DF ANTIBAN ESP (READ-ONLY)";
    title.textColor = [UIColor colorWithRed:0.2 green:0.95 blue:0.5 alpha:1.0];
    title.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    [_menuCard addSubview:title];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(218, 6, 30, 30);
    [closeBtn setTitle:@"✕" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor lightGrayColor] forState:UIControlStateNormal];
    [closeBtn addTarget:self action:@selector(toggleMenuCard) forControlEvents:UIControlEventTouchUpInside];
    [_menuCard addSubview:closeBtn];

    [self addToggleRowToCard:@"Master ESP" y:40 tag:1 initial:YES];
    [self addToggleRowToCard:@"2D Box ESP" y:76 tag:2 initial:YES];
    [self addToggleRowToCard:@"Thanh Máu (Health)" y:112 tag:3 initial:YES];
    [self addToggleRowToCard:@"Tự Ngắt Khi Có Spectate" y:148 tag:4 initial:YES];

    _distLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 186, 228, 18)];
    _distLabel.text = @"Tầm quét tối đa: 300m";
    _distLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    _distLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    [_menuCard addSubview:_distLabel];

    UISlider *distSlider = [[UISlider alloc] initWithFrame:CGRectMake(14, 206, 228, 22)];
    distSlider.minimumValue = 50.0f;
    distSlider.maximumValue = 400.0f;
    distSlider.value = 300.0f;
    distSlider.tintColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.48 alpha:1.0];
    [distSlider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [_menuCard addSubview:distSlider];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(14, 236, 228, 18)];
    hint.text = @"Chạm đúp 3 ngón tay để ẩn/hiện toàn bộ HUD";
    hint.textColor = [UIColor grayColor];
    hint.font = [UIFont systemFontOfSize:10];
    hint.textAlignment = NSTextAlignmentCenter;
    [_menuCard addSubview:hint];

    [vc.view addSubview:_menuCard];

    __weak typeof(self) weakSelf = self;
    _espOverlay.onTelemetryUpdated = ^(int spectators, int risk, BOOL panicked) {
        if (panicked) {
            weakSelf.statusBanner.text = [NSString stringWithFormat:@"⚠️ SPECTATED (%d) • ESP PAUSED", spectators];
            weakSelf.statusBanner.textColor = [UIColor colorWithRed:1.0 green:0.32 blue:0.32 alpha:1.0];
            weakSelf.statusBanner.layer.borderColor = [UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.85].CGColor;
            weakSelf.floatingPill.layer.borderColor = [UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.9].CGColor;
        } else {
            weakSelf.statusBanner.text = [NSString stringWithFormat:@"SAFE • SPECTATORS: %d • RISK: %d%%", spectators, risk];
            weakSelf.statusBanner.textColor = [UIColor colorWithRed:0.2 green:0.95 blue:0.5 alpha:1.0];
            weakSelf.statusBanner.layer.borderColor = [UIColor colorWithRed:0.15 green:0.9 blue:0.45 alpha:0.6].CGColor;
            weakSelf.floatingPill.layer.borderColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.48 alpha:0.9].CGColor;
        }
    };
}

- (void)addToggleRowToCard:(NSString *)titleText y:(CGFloat)y tag:(NSInteger)tag initial:(BOOL)on {
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, 175, 28)];
    lbl.text = titleText;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [_menuCard addSubview:lbl];

    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(194, y - 1, 51, 31)];
    sw.transform = CGAffineTransformMakeScale(0.75, 0.75);
    sw.on = on;
    sw.tag = tag;
    sw.onTintColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.48 alpha:1.0];
    [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    [_menuCard addSubview:sw];
}

- (void)switchChanged:(UISwitch *)sender {
    switch (sender.tag) {
        case 1: self.espOverlay.masterEspEnabled = sender.isOn; break;
        case 2: self.espOverlay.boxEnabled = sender.isOn; break;
        case 3: self.espOverlay.healthEnabled = sender.isOn; break;
        case 4: self.espOverlay.autoPanicEnabled = sender.isOn; break;
        default: break;
    }
}

- (void)sliderChanged:(UISlider *)sender {
    self.espOverlay.maxDistance = sender.value;
    self.distLabel.text = [NSString stringWithFormat:@"Tầm quét tối đa: %.0fm", sender.value];
}

- (void)toggleMenuCard {
    self.menuCard.hidden = !self.menuCard.hidden;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.rootViewController.view];
    CGPoint center = self.floatingPill.center;
    self.floatingPill.center = CGPointMake(center.x + delta.x, center.y + delta.y);
    [pan setTranslation:CGPointZero inView:self.rootViewController.view];
}

- (void)handleCardPan:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.rootViewController.view];
    CGPoint center = self.menuCard.center;
    self.menuCard.center = CGPointMake(center.x + delta.x, center.y + delta.y);
    [pan setTranslation:CGPointZero inView:self.rootViewController.view];
}

- (void)handleThreeFingerDoubleTap:(UITapGestureRecognizer *)tap {
    if (tap.state == UIGestureRecognizerStateRecognized) {
        self.hidden = !self.hidden;
    }
}

@end

// ============================================================================
// 6. KHỞI TẠO TRỄ 25 GIÂY (VƯỢT QUA QUÉT SẢNH BAN ĐẦU CỦA ACE)
// ============================================================================
static DFESPOverlayWindow *gOverlayWin = nil;
static DFMenuHUDWindow *gHudWin = nil;

__attribute__((constructor))
static void InitializeAntibanESP() {
    // Kích hoạt ẩn dyld ngay khi nạp
    ActivateDyldCloaking();

    // Trì hoãn 25 giây để qua hẳn bước xác thực sảnh đăng nhập của ACE
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CGRect bounds = [UIScreen mainScreen].bounds;
        gOverlayWin = [[DFESPOverlayWindow alloc] initWithFrame:bounds];
        gHudWin = [[DFMenuHUDWindow alloc] initWithFrame:bounds overlay:gOverlayWin];

        for (UIWindowScene *scene in [UIApplication sharedApplication].connectedScenes) {
            for (UIWindow *w in scene.windows) {
                if (w != gOverlayWin && w != gHudWin) {
                    UITapGestureRecognizer *tap3 = [[UITapGestureRecognizer alloc] initWithTarget:gHudWin action:@selector(handleThreeFingerDoubleTap:)];
                    tap3.numberOfTouchesRequired = 3;
                    tap3.numberOfTapsRequired = 2;
                    [w addGestureRecognizer:tap3];
                }
            }
        }
    });
}

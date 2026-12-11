//
//  Radar.mm —— 注入到和平精英进程里的坐标读取器
//
//  原理：dylib 和游戏在同一个进程，直接读自己的地址空间，不需要 task_for_pid。
//        用"特征扫描"找 UWorld（不依赖绝对偏移，跨版本可用），
//        再按结构体字段偏移遍历 Actor 读坐标。
//
//  编译（Mac）：
//    clang++ -dynamiclib -arch arm64 -O2 \
//      -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
//      -miphoneos-version-min=14.0 \
//      -framework Foundation -framework UIKit \
//      Radar.mm -o Radar.dylib
//    codesign -f -s - Radar.dylib
//
//  输出：NSLog（Console.app / idevicesyslog 可看）
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
#import <dispatch/dispatch.h>
#import <math.h>
#import <unistd.h>
#import <string.h>

// ---- 结构体字段偏移（跨 UE 版本基本稳定，来自 offsets.json）----
#define OFF_WORLD_LEVEL      0xB8   // UWorld::PersistentLevel
#define OFF_LEVEL_ACTORS     0xA0   // ULevel::Actors  (TArray)
#define OFF_ACT_ROOTCOMP     0x260  // AActor::RootComponent
#define OFF_RC_LOCATION      0x200  // USceneComponent::RelativeLocation
#define OFF_RC_YAW           0x1DC  // RelativeRotation.Yaw
#define OFF_CHR_CAPSULE      0x668  // ACharacter::CapsuleComponent
#define OFF_CAP_HALFHEIGHT   0x7F0  // UCapsuleComponent::HalfHeight
#define OFF_CHR_TEAMID       0xB78
#define OFF_CHR_HEALTH       0x1060
#define OFF_CHR_ISAI         0xB94
#define OFF_CHR_DEAD         0x10E0

#define LOG(fmt, ...) NSLog(@"[Radar] %@", [NSString stringWithFormat:(fmt), ##__VA_ARGS__])

// 判断指针是否落在已映射、可读的内存里（避免野指针崩溃）
static bool readable(const void *p) {
    if (!p) return false;
    uintptr_t addr = (uintptr_t)p;
    if (addr < 0x100000000ULL || addr > 0x400000000ULL) return false;
    mach_vm_address_t a = addr;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_port_t obj = MACH_PORT_NULL;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    kern_return_t kr = mach_vm_region(mach_task_self(), &a, &size,
                                      VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                      &cnt, &obj);
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    if (kr != KERN_SUCCESS) return false;
    return (info.protection & VM_PROT_READ) != 0;
}

template <typename T>
static T rd(const void *base, size_t off) {
    T v = {};
    memcpy(&v, (const char *)base + off, sizeof(T));
    return v;
}

// 主二进制（UE 游戏本体）的 __DATA 段范围
static bool data_segment(uintptr_t *out_start, uintptr_t *out_size) {
    const struct mach_header_64 *hdr = NULL;
    intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) {   // 主可执行文件
            hdr = (const struct mach_header_64 *)h;
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!hdr) return false;

    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            char name[17] = {0};
            memcpy(name, seg->segname, 16);
            if (strncmp(name, "__DATA", 6) == 0 && seg->vmsize > 0x1000) {
                *out_start = (uintptr_t)seg->vmaddr + slide;
                *out_size = (uintptr_t)seg->vmsize;
                LOG(@"找到 %s 段: 0x%lx + 0x%lx", name,
                    (unsigned long)*out_start, (unsigned long)*out_size);
                return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

// 扫 __DATA 段找 UWorld
static void *find_u_world(void) {
    uintptr_t start = 0, size = 0;
    if (!data_segment(&start, &size)) {
        LOG(@"没找到 __DATA 段");
        return NULL;
    }

    int candidates = 0;
    for (uintptr_t addr = start; addr + 8 < start + size; addr += 8) {
        void *p = *(void **)addr;
        if (!readable(p)) continue;

        void *level = rd<void *>(p, OFF_WORLD_LEVEL);
        if (!readable(level)) continue;

        void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
        int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
        if (!readable(actors) || num < 50 || num > 20000) continue;

        // 验证前几个 actor 的结构
        bool ok = false;
        for (int k = 0; k < 4 && k < num; k++) {
            void *a = rd<void *>(actors, k * 8);
            if (!readable(a)) continue;
            void *root = rd<void *>(a, OFF_ACT_ROOTCOMP);
            if (!readable(root)) continue;
            float x = rd<float>(root, OFF_RC_LOCATION);
            float y = rd<float>(root, OFF_RC_LOCATION + 4);
            float z = rd<float>(root, OFF_RC_LOCATION + 8);
            if (isfinite(x) && isfinite(y) && isfinite(z) &&
                fabsf(x) < 1e6f && fabsf(y) < 1e6f && fabsf(z) < 1e5f) {
                ok = true;
                break;
            }
        }
        if (ok) {
            LOG(@"✓ 命中 UWorld 槽位 0x%lx  UWorld=%p  Level=%p  Actors=%d",
                (unsigned long)addr, p, level, num);
            candidates++;
            if (candidates >= 1) return p;   // 第一个命中就用
        }
    }
    LOG(@"扫描结束，未命中");
    return NULL;
}

// 遍历 Actor 打印坐标
static void dump_actors(void *world) {
    void *level = rd<void *>(world, OFF_WORLD_LEVEL);
    if (!readable(level)) { LOG(@"level 失效"); return; }
    void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
    int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
    if (!readable(actors) || num <= 0) { LOG(@"actors 失效"); return; }

    LOG(@"==== Actor 列表 (%d 个) ====", num);
    int shown = 0;
    for (int i = 0; i < num && shown < 60; i++) {
        void *a = rd<void *>(actors, i * 8);
        if (!readable(a)) continue;
        void *root = rd<void *>(a, OFF_ACT_ROOTCOMP);
        if (!readable(root)) continue;
        float x = rd<float>(root, OFF_RC_LOCATION);
        float y = rd<float>(root, OFF_RC_LOCATION + 4);
        float z = rd<float>(root, OFF_RC_LOCATION + 8);
        if (!isfinite(x) || fabsf(x) > 1e6f) continue;

        float yaw = rd<float>(root, OFF_RC_YAW);
        int team = rd<int>(a, OFF_CHR_TEAMID);
        int hp = rd<int>(a, OFF_CHR_HEALTH);
        bool dead = rd<bool>(a, OFF_CHR_DEAD);
        bool isai = rd<bool>(a, OFF_CHR_ISAI);

        float halfH = 0;
        void *cap = rd<void *>(a, OFF_CHR_CAPSULE);
        if (readable(cap)) halfH = rd<float>(cap, OFF_CAP_HALFHEIGHT);

        LOG(@"[%3d] %p pos=(%.1f, %.1f, %.1f) yaw=%.1f team=%d hp=%d dead=%d ai=%d halfH=%.1f",
            i, a, x, y, z, yaw, team, hp, (int)dead, (int)isai, halfH);
        shown++;
    }
    LOG(@"==== 结束（显示 %d 个）====", shown);
}

static void radar_tick(void) {
    static void *s_world = NULL;
    if (!s_world || !readable(s_world)) {
        s_world = find_u_world();
        if (!s_world) return;
    }
    dump_actors(s_world);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib 已注入  pid=%d", getpid());
    // 等游戏初始化完再扫
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (int i = 0; i < 60; i++) {
            sleep(2);
            @autoreleasepool {
                radar_tick();
            }
        }
        LOG(@"扫描循环结束");
    });
}

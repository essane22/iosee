//
//  Radar.mm —— 注入到和平精英进程里的坐标读取器
//
//  dylib 和游戏同进程，直接读自己的地址空间（不需要 task_for_pid）。
//  用特征扫描找 UWorld（不依赖绝对偏移），再按结构体字段偏移遍历 Actor 读坐标。
//
//  GitHub Actions 编译参数见 .github/workflows/build-radar.yml
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach/vm_region.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <math.h>
#import <unistd.h>
#import <string.h>

// ---- 结构体字段偏移（跨 UE 版本基本稳定）----
#define OFF_WORLD_LEVEL      0xB8
#define OFF_LEVEL_ACTORS     0xA0
#define OFF_ACT_ROOTCOMP     0x260
#define OFF_RC_LOCATION      0x200
#define OFF_RC_YAW           0x1DC
#define OFF_CHR_CAPSULE      0x668
#define OFF_CAP_HALFHEIGHT   0x7F0
#define OFF_CHR_TEAMID       0xB78
#define OFF_CHR_HEALTH       0x1060
#define OFF_CHR_ISAI         0xB94
#define OFF_CHR_DEAD         0x10E0

// iOS 13+ 的 NSLog 会把参数标记成 <private>，必须同时用 os_log 的 %{public}s
#define LOG(fmt, ...) do { \
    NSString *__msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    NSLog(@"[Radar] %@", __msg); \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

// 快速地址范围检查（不触发任何系统调用，用于大范围扫描）
static inline bool in_range(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= 0x100000000ULL && a < 0x400000000ULL;
}

// 精确可读性检查（iOS 用 vm_region_64，mach_vm_region 是 macOS 专用）
static bool readable_exact(const void *p) {
    if (!in_range(p)) return false;
    vm_address_t addr = (vm_address_t)(uintptr_t)p;
    vm_size_t region_size = 0;
    vm_region_basic_info_data_64_t info;
    mach_port_t object_name = MACH_PORT_NULL;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;

    kern_return_t kr = vm_region_64(mach_task_self(), &addr, &region_size,
                                    VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, &object_name);
    if (object_name != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), object_name);
    }
    if (kr != KERN_SUCCESS) return false;
    return (info.protection & VM_PROT_READ) != 0;
}

template <typename T>
static inline T rd(const void *base, size_t off) {
    T v = {};
    memcpy(&v, (const char *)base + off, sizeof(T));
    return v;
}

// 取主可执行文件的 __DATA 段范围
static bool data_segment(uintptr_t *out_start, uintptr_t *out_size) {
    const struct mach_header_64 *hdr = NULL;
    intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) {
            hdr = (const struct mach_header_64 *)h;
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!hdr) {
        LOG(@"找不到主可执行文件");
        return false;
    }

    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            char name[17];
            memset(name, 0, sizeof(name));
            memcpy(name, seg->segname, 16);
            if (strncmp(name, "__DATA", 6) == 0 && seg->vmsize > 0x1000) {
                *out_start = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
                *out_size = (uintptr_t)seg->vmsize;
                LOG(@"段 %s: base=0x%lx size=0x%lx", name,
                    (unsigned long)*out_start, (unsigned long)*out_size);
                return true;
            }
        }
        p += lc->cmdsize;
    }
    LOG(@"没找到 __DATA 段");
    return false;
}

// 扫 __DATA 段找 UWorld
static void *find_u_world(void) {
    uintptr_t start = 0, size = 0;
    if (!data_segment(&start, &size)) return NULL;

    uintptr_t scanned = 0;
    for (uintptr_t addr = start; addr + 8 < start + size; addr += 8) {
        scanned++;
        void *p = *(void **)addr;
        if (!in_range(p)) continue;

        void *level = rd<void *>(p, OFF_WORLD_LEVEL);
        if (!in_range(level)) continue;

        void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
        int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
        if (!in_range(actors) || num < 50 || num > 20000) continue;

        // 候选命中，做精确检查
        if (!readable_exact(p) || !readable_exact(level) || !readable_exact(actors)) continue;

        bool ok = false;
        for (int k = 0; k < 4 && k < num; k++) {
            void *a = rd<void *>(actors, (size_t)k * 8);
            if (!in_range(a)) continue;
            void *root = rd<void *>(a, OFF_ACT_ROOTCOMP);
            if (!in_range(root)) continue;
            if (!readable_exact(a) || !readable_exact(root)) continue;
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
            LOG(@"命中 UWorld 槽位 0x%lx  world=%p level=%p actors=%d (扫描 %lu 项)",
                (unsigned long)addr, p, level, num, (unsigned long)scanned);
            return p;
        }
    }
    LOG(@"扫描结束未命中（共 %lu 项）", (unsigned long)scanned);
    return NULL;
}

static void dump_actors(void *world) {
    void *level = rd<void *>(world, OFF_WORLD_LEVEL);
    if (!readable_exact(level)) { LOG(@"level 失效"); return; }
    void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
    int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
    if (!readable_exact(actors) || num <= 0) { LOG(@"actors 失效"); return; }

    LOG(@"==== Actor 列表 %d 个 ====", num);
    int shown = 0;
    for (int i = 0; i < num && shown < 60; i++) {
        void *a = rd<void *>(actors, (size_t)i * 8);
        if (!in_range(a)) continue;
        void *root = rd<void *>(a, OFF_ACT_ROOTCOMP);
        if (!in_range(root)) continue;
        if (!readable_exact(a) || !readable_exact(root)) continue;
        float x = rd<float>(root, OFF_RC_LOCATION);
        float y = rd<float>(root, OFF_RC_LOCATION + 4);
        float z = rd<float>(root, OFF_RC_LOCATION + 8);
        if (!isfinite(x) || fabsf(x) > 1e6f) continue;

        float yaw = rd<float>(root, OFF_RC_YAW);
        int team = rd<int>(a, OFF_CHR_TEAMID);
        int hp = rd<int>(a, OFF_CHR_HEALTH);
        unsigned char dead = rd<unsigned char>(a, OFF_CHR_DEAD);
        unsigned char isai = rd<unsigned char>(a, OFF_CHR_ISAI);

        float halfH = 0;
        void *cap = rd<void *>(a, OFF_CHR_CAPSULE);
        if (in_range(cap) && readable_exact(cap)) halfH = rd<float>(cap, OFF_CAP_HALFHEIGHT);

        LOG(@"[%3d] %p pos=(%.1f, %.1f, %.1f) yaw=%.1f team=%d hp=%d dead=%d ai=%d halfH=%.1f",
            i, a, x, y, z, yaw, team, hp, (int)dead, (int)isai, halfH);
        shown++;
    }
    LOG(@"==== 结束 显示 %d 个 ====", shown);
}

static void radar_tick(void) {
    static void *s_world = NULL;
    if (!s_world || !readable_exact(s_world)) {
        s_world = find_u_world();
        if (!s_world) return;
    }
    dump_actors(s_world);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (int i = 0; i < 30; i++) {
            sleep(2);
            @autoreleasepool {
                radar_tick();
            }
        }
        LOG(@"扫描循环结束");
    });
}

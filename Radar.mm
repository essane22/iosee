//
//  Radar.mm —— v9：全地址空间扫描（照搬 Via 的方法论）
//
//  v8 的问题：只扫 __DATA 段，段布局猜错就全错。
//  v9 改成：
//    1. mach_vm_region_recurse 枚举整个进程地址空间
//    2. 每块批量读（最多 1MB）
//    3. 在缓冲区里做结构验证（不依赖段布局）
//  这正是 Via 那个外挂的做法（反汇编确认过）。
//

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach/vm_region.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <math.h>
#import <unistd.h>
#import <string.h>

#define LOG(fmt, ...) do { \
    NSString *__msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

static bool safe_read(uintptr_t addr, void *buf, size_t size) {
    if (addr < 0x10000) return false;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)size, (vm_address_t)(uintptr_t)buf, &out);
    return kr == KERN_SUCCESS && out == size;
}
static bool safe_u64(uintptr_t a, uint64_t *o) { return safe_read(a, o, 8); }
static bool safe_u32(uintptr_t a, uint32_t *o) { return safe_read(a, o, 4); }
static bool safe_ptr(uintptr_t a, uintptr_t *o) { return safe_read(a, o, 8); }

// GWorld 定位：UWorld -> (+0xB8) Level -> (+0xA0) Actors 数组 (+0xA8) 数量
// 验证：前 16 个 actor 指针互不相同、都在合理范围
static uintptr_t g_world = 0, g_level = 0, g_actors = 0;
static int g_num = 0;

static bool validate(uintptr_t world, uintptr_t *out_level, uintptr_t *out_actors, int *out_num) {
    uintptr_t level = 0;
    if (!safe_ptr(world + 0xB8, &level)) return false;
    if (level < 0x100000000ULL || level > 0x700000000ULL) return false;

    uintptr_t actors = 0;
    if (!safe_ptr(level + 0xA0, &actors)) return false;
    if (actors < 0x100000000ULL || actors > 0x700000000ULL) return false;

    uint32_t num = 0;
    if (!safe_u32(level + 0xA8, &num)) return false;
    if (num < 20 || num > 30000) return false;

    // 前 16 个指针必须互不相同
    uint64_t seen[16];
    int ns = 0;
    for (int i = 0; i < 16 && i < (int)num; i++) {
        uint64_t a = 0;
        if (!safe_u64(actors + (uintptr_t)i * 8, &a)) return false;
        if (a < 0x100000000ULL || a > 0x700000000ULL) return false;
        for (int k = 0; k < ns; k++) if (seen[k] == a) return false;
        seen[ns++] = a;
    }
    if (ns < 16) return false;

    *out_level = level; *out_actors = actors; *out_num = (int)num;
    return true;
}

static void scan_all(void) {
    mach_vm_address_t addr = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;

    uint8_t *buf = (uint8_t *)malloc(1024 * 1024);
    if (!buf) { LOG(@"malloc 失败"); return; }

    int regions = 0, read_ok = 0;
    uintptr_t total_mb = 0;

    while (true) {
        kern_return_t kr = vm_region_64(mach_task_self(), (vm_address_t *)&addr, (vm_size_t *)&size,
                                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                        &cnt, &obj);
        if (obj != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), obj);
            obj = MACH_PORT_NULL;
        }
        if (kr != KERN_SUCCESS) break;
        regions++;

        bool readable = (info.protection & VM_PROT_READ) != 0;
        bool user = addr >= 0x100000000ULL && addr < 0x700000000ULL;

        if (readable && user && size >= 0x1000) {
            mach_vm_address_t cur = addr;
            mach_vm_address_t end = addr + size;
            while (cur < end) {
                mach_vm_size_t chunk = end - cur;
                if (chunk > 1024 * 1024) chunk = 1024 * 1024;
                if (safe_read(cur, buf, (size_t)chunk)) {
                    read_ok++;
                    total_mb += (uintptr_t)(chunk / 1024 / 1024);
                    // 每 8 字节当候选指针
                    for (size_t off = 0; off + 8 <= (size_t)chunk; off += 8) {
                        uint64_t p = 0;
                        memcpy(&p, buf + off, 8);
                        if (p < 0x100000000ULL || p > 0x700000000ULL) continue;
                        uintptr_t lv = 0, ac = 0; int n = 0;
                        if (validate((uintptr_t)p, &lv, &ac, &n)) {
                            g_world = (uintptr_t)p; g_level = lv; g_actors = ac; g_num = n;
                            LOG(@"★ 找到 UWorld! 槽位=0x%lx world=0x%lx level=0x%lx actors=%d",
                                (unsigned long)(cur + off), (unsigned long)p,
                                (unsigned long)lv, n);
                            free(buf);
                            return;
                        }
                    }
                }
                cur += chunk;
            }
        }
        addr += size;
    }
    free(buf);
    LOG(@"扫描完成：%d 个区域，读到 %d 块，共 %lu MB，未命中",
        regions, read_ok, (unsigned long)total_mb);
}

// 用找到的 world 打印玩家坐标
static void dump_players(void) {
    if (!g_world) return;
    LOG(@"==== 坐标 (world=0x%lx actors=%d) ====",
        (unsigned long)g_world, g_num);
    int shown = 0;
    for (int i = 0; i < g_num && shown < 25; i++) {
        uintptr_t a = 0;
        if (!safe_ptr(g_actors + (uintptr_t)i * 8, &a)) continue;
        uintptr_t root = 0;
        if (!safe_ptr(a + 0x260, &root)) continue;
        if (root < 0x100000000ULL || root > 0x700000000ULL) continue;
        float x = 0, y = 0, z = 0;
        if (!safe_read(root + 0x200, &x, 4)) continue;
        if (!safe_read(root + 0x204, &y, 4)) continue;
        if (!safe_read(root + 0x208, &z, 4)) continue;
        if (!isfinite(x) || !isfinite(y) || !isfinite(z)) continue;
        if (fabsf(x) < 50.f && fabsf(y) < 50.f) continue;   // 原点附近跳过
        if (fabsf(x) > 200000.f || fabsf(y) > 200000.f) continue;
        LOG(@"[%3d] actor=0x%lx pos=(%.1f, %.1f, %.1f)", i, (unsigned long)a, x, y, z);
        shown++;
    }
    LOG(@"==== 显示 %d 个 ====", shown);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v9 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        sleep(15);
        @autoreleasepool {
            LOG(@"开始全地址空间扫描 ...");
            scan_all();
        }
        if (g_world) {
            for (int i = 0; i < 20; i++) {
                sleep(3);
                @autoreleasepool { dump_players(); }
            }
        }
        LOG(@"v9 结束");
    });
}

#pragma once

/* HUD 象牙白纠色器：设计稿 #F1E7D6 在这块 1.75" AMOLED 上「发红严重」，这里把它
 * 折算成面板上真正看起来是象牙白的 565 码位。发红是三个来源叠出来的：
 *
 *  1. RGB565 取整：r=241 -> r5=30 -> 回扩 247，红白送 +6 级；b=214 -> b5=26 -> 214
 *     原地不动。暖度从设计稿的 27 级被抬到 33 级。
 *  2. 面板本身在高亮度档偏暖（moto_color_fix 亮端要削红就是这个原因），再叠约
 *     +5 级红、掉约 2 级蓝。
 *  3. moto_color_fix 只处理红蓝码相等的中性像素，象牙白 r5=30 / b5=26 第一行判断
 *     就原样返回，拿不到任何补偿。
 *
 * 所以纠正器只做两步，全部整数运算：
 *  a) 定目标：按亮度把设计色向「同亮度中性色」插值，MOTO_HUD_KEEP_WARM 决定保留
 *     多少暖度（0 = 完全中性，100 = 原设计暖度）。这是唯一的观感旋钮。
 *  b) 选码位：在 565 网格的邻域里枚举候选，误差按「预测上屏值」（写入值 + 面板
 *     暖偏）而不是写入值来算，红蓝权重加倍。预扣面板暖偏由这一步自然完成——
 *     直接找哪个码位上屏后最贴近 a 的目标，而不是先减再量化被四舍五入抬回去。
 *
 * 返回纠正后的 24 位色（红蓝取 5 位、绿取 6 位的整码位回扩值），调用方继续丢给
 * lv_color_hex() 即可：这些值右移 3/2 位能精确还原所选码位，不会再吃一次取整误差。
 * 单次调用约 27 次整数比较，导航每帧调十几次可以忽略。 */

#include <stdint.h>

/* 保留多少设计稿的暖度。首版 0xF1E7D6 直出被判定「发红严重」，先取 45%：
 * 预测上屏约 (235,230,220)，仍是暖白但不往珊瑚色走。还觉得暖就调到 30 左右，
 * 觉得象牙味被抹平、发灰了再调回 60~70。 */
#define MOTO_HUD_KEEP_WARM 45

/* 面板暖偏，单位 8 位级。量级取自 moto_color_fix 的亮端规则：纯白按 duty≈9/16
 * 削一档 r5，平均约 4.5 级，这里取整为 5。 */
#define MOTO_HUD_PANEL_RED_GAIN 5
#define MOTO_HUD_PANEL_BLUE_LOSS 2

#if defined(__cplusplus)
/* constexpr 函数在 C++17 里隐式 inline，头文件多 TU 包含不会重定义。 */
#define MOTO_HUD_API constexpr
#else
#define MOTO_HUD_API static inline
#endif

MOTO_HUD_API uint32_t moto_hud_tone(uint32_t design)
{
    const int r = (int)((design >> 16) & 0xFFU);
    const int g = (int)((design >> 8) & 0xFFU);
    const int b = (int)(design & 0xFFU);

    /* a) 同亮度中性目标：Rec.709 权重直接打在伽马域上，高亮度窄区间够用。 */
    const int lum = (r * 2126 + g * 7152 + b * 722 + 5000) / 10000;
    const int tr = lum + (r - lum) * MOTO_HUD_KEEP_WARM / 100;
    const int tg = lum + (g - lum) * MOTO_HUD_KEEP_WARM / 100;
    const int tb = lum + (b - lum) * MOTO_HUD_KEEP_WARM / 100;

    /* b) 565 邻域择优。以目标码位为中心各取 -1/0/+1，红蓝 5 位、绿 6 位。 */
    const int r5 = tr >> 3;
    const int g6 = tg >> 2;
    const int b5 = tb >> 3;
    int best_r = r5;
    int best_g = g6;
    int best_b = b5;
    int best_cost = 0x7FFFFFFF;
    for (int i = -1; i <= 1; ++i) {
        for (int j = -1; j <= 1; ++j) {
            for (int k = -1; k <= 1; ++k) {
                const int cr = r5 + i;
                const int cg = g6 + j;
                const int cb = b5 + k;
                if (cr < 0 || cg < 0 || cb < 0 || cr > 31 || cg > 63 || cb > 31) {
                    continue;
                }
                const int pr = cr * 255 / 31 + MOTO_HUD_PANEL_RED_GAIN;
                const int pg = cg * 255 / 63;
                const int pb = cb * 255 / 31 - MOTO_HUD_PANEL_BLUE_LOSS;
                const int dr = pr - tr;
                const int dg = pg - tg;
                const int db = pb - tb;
                const int cost = 2 * dr * dr + dg * dg + 2 * db * db;
                if (cost < best_cost) {
                    best_cost = cost;
                    best_r = cr;
                    best_g = cg;
                    best_b = cb;
                }
            }
        }
    }

    const int out_r = best_r * 255 / 31;
    const int out_g = best_g * 255 / 63;
    const int out_b = best_b * 255 / 31;
    return ((uint32_t)out_r << 16) | ((uint32_t)out_g << 8) | (uint32_t)out_b;
}

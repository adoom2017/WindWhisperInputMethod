#include "CandidateLayout.h"

#include <cstdio>
#include <string>
#include <vector>

#define CHECK(condition)                                                \
    do {                                                                \
        if (!(condition)) {                                             \
            std::fprintf(stderr, "CandidateLayoutTest failed at %d\n",  \
                         __LINE__);                                     \
            return __LINE__;                                            \
        }                                                               \
    } while (false)

int main() {
    using namespace fengyu;

    // 1. Normalization & clamping.
    CHECK(ClampCornerRadius(-5) == kMinCornerRadius);
    CHECK(ClampCornerRadius(99) == kMaxCornerRadius);
    CHECK(ClampCornerRadius(8) == 8);
    CHECK(ClampPanelPadding(-2) == kMinPanelPadding);
    CHECK(ClampPanelPadding(42) == kMaxPanelPadding);

    CandidateAppearance dirty;
    dirty.chinese_font = L"";
    dirty.english_font = L"";
    dirty.corner_radius = 999;
    dirty.panel_padding = -3;
    const CandidateAppearance clean = NormalizeCandidateAppearance(dirty);
    CHECK(clean.chinese_font == L"Microsoft YaHei UI");
    CHECK(clean.english_font == L"Segoe UI");
    CHECK(clean.corner_radius == kMaxCornerRadius);
    CHECK(clean.panel_padding == kMinPanelPadding);

    // 2. Metrics match DESIGN_SYSTEM.md for Standard and scale cleanly for
    // Compact / Relaxed.
    const CandidateMetrics standard = ResolveCandidateMetrics({});
    CHECK(standard.panel_padding == 4);
    CHECK(standard.corner_radius == 8);
    CHECK(standard.item_height == 30);
    CHECK(standard.item_padding_x == 8);
    CHECK(standard.index_gap == 5);
    CHECK(standard.primary_font_size == 19);
    CHECK(standard.secondary_font_size == 15);

    CandidateAppearance compact_app;
    compact_app.density = CandidateDensity::Compact;
    const CandidateMetrics compact = ResolveCandidateMetrics(compact_app);
    CHECK(compact.item_height < standard.item_height);
    CHECK(compact.primary_font_size < standard.primary_font_size);

    CandidateAppearance relaxed_app;
    relaxed_app.density = CandidateDensity::Relaxed;
    const CandidateMetrics relaxed = ResolveCandidateMetrics(relaxed_app);
    CHECK(relaxed.item_height > standard.item_height);
    CHECK(relaxed.primary_font_size > standard.primary_font_size);

    // 3. Dual-font run splitting.
    CHECK(SplitFontRuns(L"").empty());
    {
        const auto runs = SplitFontRuns(L"中华人民共和国");
        CHECK(runs.size() == 1);
        CHECK(runs[0].script == FontScript::Chinese);
        CHECK(runs[0].offset == 0 && runs[0].length == 7);
    }
    {
        const auto runs = SplitFontRuns(L"VS Code 1.95");
        CHECK(runs.size() == 1);
        CHECK(runs[0].script == FontScript::English);
        CHECK(runs[0].offset == 0 && runs[0].length == 12);
    }
    {
        const std::wstring mixed = L"VSCode输入法123测试";
        const auto runs = SplitFontRuns(mixed);
        CHECK(runs.size() == 4);
        CHECK(runs[0].script == FontScript::English);
        CHECK(mixed.substr(runs[0].offset, runs[0].length) == L"VSCode");
        CHECK(runs[1].script == FontScript::Chinese);
        CHECK(mixed.substr(runs[1].offset, runs[1].length) == L"输入法");
        CHECK(runs[2].script == FontScript::English);
        CHECK(mixed.substr(runs[2].offset, runs[2].length) == L"123");
        CHECK(runs[3].script == FontScript::Chinese);
        CHECK(mixed.substr(runs[3].offset, runs[3].length) == L"测试");
    }
    {
        // Chinese punctuation uses Chinese font.
        const auto runs = SplitFontRuns(L"“你好”（世界）");
        CHECK(runs.size() == 1);
        CHECK(runs[0].script == FontScript::Chinese);
    }

    // 4. Horizontal layout + hit-testing + monitor clamping.
    const LayoutRect work{0, 0, 1920, 1040};
    const std::vector<CandidateItemMeasure> items = {
        {8, 40, 0},
        {8, 60, 20},
        {8, 50, 0},
    };
    {
        CandidateAppearance app;
        app.layout = CandidateLayoutDirection::Horizontal;
        const auto layout =
            ComputeCandidateLayout(app, 96, items, 3, work, {100, 200});
        CHECK(layout.has_pager);
        CHECK(layout.item_rects.size() == 3);
        CHECK(layout.height == 4 * 2 + 30);
        // Items laid out left-to-right on the same row.
        CHECK(layout.item_rects[0].left == 4);
        CHECK(layout.item_rects[1].left > layout.item_rects[0].right);
        CHECK(layout.item_rects[2].left > layout.item_rects[1].right);
        CHECK(layout.item_rects[0].top == layout.item_rects[2].top);
        CHECK(layout.pager_divider_rect.left >= layout.item_rects[2].right);

        // Hit-testing items and pager.
        const auto hit0 = HitTestCandidateLayout(
            layout, layout.item_rects[0].left + 2, layout.item_rects[0].top + 2);
        CHECK(hit0.kind == CandidateHitKind::Item && hit0.index == 0);
        const auto hit2 = HitTestCandidateLayout(
            layout, layout.item_rects[2].left + 2, layout.item_rects[2].top + 2);
        CHECK(hit2.kind == CandidateHitKind::Item && hit2.index == 2);
        const auto hit_prev = HitTestCandidateLayout(
            layout, layout.pager_prev_rect.left + 2, layout.height / 2);
        CHECK(hit_prev.kind == CandidateHitKind::PrevPage);
        const auto hit_next = HitTestCandidateLayout(
            layout, layout.pager_next_rect.left + 2, layout.height / 2);
        CHECK(hit_next.kind == CandidateHitKind::NextPage);
        const auto hit_none = HitTestCandidateLayout(layout, -5, -5);
        CHECK(hit_none.kind == CandidateHitKind::None);

        // Anchor near bottom flips window above caret.
        const auto flipped =
            ComputeCandidateLayout(app, 96, items, 1, work, {1880, 1030});
        CHECK(flipped.window_rect.right <= work.right);
        CHECK(flipped.window_rect.bottom <= work.bottom);
        CHECK(flipped.window_rect.top < 1030);
    }

    // 5. Vertical layout + hit-testing + custom padding & compact density.
    {
        CandidateAppearance app;
        app.layout = CandidateLayoutDirection::Vertical;
        app.density = CandidateDensity::Compact;
        app.panel_padding = 6;
        const auto layout =
            ComputeCandidateLayout(app, 96, items, 4, work, {300, 300});
        CHECK(layout.has_pager);
        CHECK(layout.item_rects.size() == 3);
        // Stacked top-to-bottom with identical left/right bounds.
        CHECK(layout.item_rects[0].left == 6);
        CHECK(layout.item_rects[0].left == layout.item_rects[1].left);
        CHECK(layout.item_rects[0].right == layout.item_rects[2].right);
        CHECK(layout.item_rects[1].top > layout.item_rects[0].bottom);
        CHECK(layout.item_rects[2].top > layout.item_rects[1].bottom);
        // Pager below all items.
        CHECK(layout.pager_divider_rect.top >= layout.item_rects[2].bottom);
        CHECK(layout.pager_prev_rect.top >= layout.pager_divider_rect.bottom);
        CHECK(layout.pager_next_rect.left > layout.pager_prev_rect.right);

        // Hit-test vertical rows & pager.
        for (size_t i = 0; i < 3; ++i) {
            const auto h = HitTestCandidateLayout(
                layout, layout.item_rects[i].left + 10,
                (layout.item_rects[i].top + layout.item_rects[i].bottom) / 2);
            CHECK(h.kind == CandidateHitKind::Item && h.index == i);
        }
        const auto hp = HitTestCandidateLayout(
            layout, layout.pager_prev_rect.left + 4,
            (layout.pager_prev_rect.top + layout.pager_prev_rect.bottom) / 2);
        CHECK(hp.kind == CandidateHitKind::PrevPage);
        const auto hn = HitTestCandidateLayout(
            layout, layout.pager_next_rect.left + 4,
            (layout.pager_next_rect.top + layout.pager_next_rect.bottom) / 2);
        CHECK(hn.kind == CandidateHitKind::NextPage);
    }

    // 6. Narrow monitor shrinks horizontal items without exceeding work width.
    {
        const LayoutRect narrow{0, 0, 260, 400};
        const std::vector<CandidateItemMeasure> wide_items = {
            {8, 180, 0},
            {8, 180, 0},
            {8, 180, 0},
        };
        const auto layout =
            ComputeCandidateLayout({}, 96, wide_items, 2, narrow, {10, 10});
        CHECK(layout.width <= narrow.width());
    }

    std::printf("CandidateLayoutTest passed\n");
    return 0;
}

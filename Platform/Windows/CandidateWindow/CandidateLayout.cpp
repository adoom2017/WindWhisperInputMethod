#include "CandidateLayout.h"

#include <algorithm>
#include <cmath>
#include <numeric>

namespace fengyu {
namespace {

int RoundScale(int value, int dpi) {
    if (dpi <= 0) dpi = 96;
    // Matches Win32 MulDiv(value, dpi, 96) rounding for positive/negative ints.
    const long long num = static_cast<long long>(value) * static_cast<long long>(dpi);
    if (num >= 0) {
        return static_cast<int>((num + 48) / 96);
    }
    return static_cast<int>((num - 48) / 96);
}

}  // namespace

int ClampCornerRadius(int radius) {
    return std::clamp(radius, kMinCornerRadius, kMaxCornerRadius);
}

int ClampPanelPadding(int padding) {
    return std::clamp(padding, kMinPanelPadding, kMaxPanelPadding);
}

CandidateAppearance NormalizeCandidateAppearance(CandidateAppearance appearance) {
    if (appearance.chinese_font.empty()) {
        appearance.chinese_font = L"Microsoft YaHei UI";
    }
    if (appearance.english_font.empty()) {
        appearance.english_font = L"Segoe UI";
    }
    if (appearance.layout != CandidateLayoutDirection::Horizontal &&
        appearance.layout != CandidateLayoutDirection::Vertical) {
        appearance.layout = CandidateLayoutDirection::Horizontal;
    }
    if (appearance.density != CandidateDensity::Compact &&
        appearance.density != CandidateDensity::Standard &&
        appearance.density != CandidateDensity::Relaxed) {
        appearance.density = CandidateDensity::Standard;
    }
    appearance.corner_radius = ClampCornerRadius(appearance.corner_radius);
    appearance.panel_padding = ClampPanelPadding(appearance.panel_padding);
    return appearance;
}

CandidateMetrics ResolveCandidateMetrics(const CandidateAppearance &raw) {
    const CandidateAppearance appearance = NormalizeCandidateAppearance(raw);
    CandidateMetrics metrics{};
    metrics.panel_padding = appearance.panel_padding;
    metrics.corner_radius = appearance.corner_radius;

    switch (appearance.density) {
    case CandidateDensity::Compact:
        metrics.highlight_radius = 4;
        metrics.item_height = 24;
        metrics.item_padding_x = 6;
        metrics.item_gap = 1;
        metrics.index_gap = 4;
        metrics.comment_gap = 4;
        metrics.min_item_width = 34;
        metrics.max_item_width = 340;
        metrics.min_vertical_width = 124;
        metrics.max_vertical_width = 460;
        metrics.pager_width = 68;
        metrics.pager_height = 24;
        metrics.primary_font_size = 17;
        metrics.secondary_font_size = 13;
        metrics.arrow_font_size = 16;
        break;
    case CandidateDensity::Relaxed:
        metrics.highlight_radius = 6;
        metrics.item_height = 36;
        metrics.item_padding_x = 11;
        metrics.item_gap = 4;
        metrics.index_gap = 6;
        metrics.comment_gap = 8;
        metrics.min_item_width = 46;
        metrics.max_item_width = 420;
        metrics.min_vertical_width = 160;
        metrics.max_vertical_width = 580;
        metrics.pager_width = 84;
        metrics.pager_height = 32;
        metrics.primary_font_size = 20;
        metrics.secondary_font_size = 16;
        metrics.arrow_font_size = 19;
        break;
    case CandidateDensity::Standard:
    default:
        // Matches docs/DESIGN_SYSTEM.md exactly.
        metrics.highlight_radius = 5;
        metrics.item_height = 30;
        metrics.item_padding_x = 8;
        metrics.item_gap = 2;
        metrics.index_gap = 5;
        metrics.comment_gap = 6;
        metrics.min_item_width = 40;
        metrics.max_item_width = 380;
        metrics.min_vertical_width = 140;
        metrics.max_vertical_width = 520;
        metrics.pager_width = 76;
        metrics.pager_height = 28;
        metrics.primary_font_size = 19;
        metrics.secondary_font_size = 15;
        metrics.arrow_font_size = 18;
        break;
    }
    return metrics;
}

bool IsEnglishFontCodePoint(uint32_t code_point) {
    if (code_point >= 0x0020 && code_point <= 0x007E) {
        return true;
    }
    if (code_point >= 0x00A0 && code_point <= 0x024F) {
        return true;
    }
    return false;
}

std::vector<FontRun> SplitFontRuns(std::wstring_view text) {
    std::vector<FontRun> runs;
    if (text.empty()) return runs;

    size_t i = 0;
    while (i < text.size()) {
        size_t step = 1;
        uint32_t cp = static_cast<uint32_t>(text[i]);
        if constexpr (sizeof(wchar_t) == 2) {
            const uint32_t unit = static_cast<uint16_t>(text[i]);
            cp = unit;
            if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < text.size()) {
                const uint32_t low = static_cast<uint16_t>(text[i + 1]);
                if (low >= 0xDC00 && low <= 0xDFFF) {
                    cp = 0x10000u + (((unit - 0xD800u) << 10) | (low - 0xDC00u));
                    step = 2;
                }
            }
        }
        const FontScript script =
            IsEnglishFontCodePoint(cp) ? FontScript::English : FontScript::Chinese;
        if (!runs.empty() && runs.back().script == script) {
            runs.back().length += step;
        } else {
            runs.push_back({i, step, script});
        }
        i += step;
    }
    return runs;
}

int ScaleDip(int value, int dpi) {
    return RoundScale(value, dpi);
}

CandidateLayoutResult ComputeCandidateLayout(
    const CandidateAppearance &raw_appearance,
    int dpi,
    const std::vector<CandidateItemMeasure> &measures,
    size_t page_count,
    const LayoutRect &work_area,
    const LayoutPoint &anchor,
    int caret_flip_offset_dip) {
    const CandidateAppearance appearance = NormalizeCandidateAppearance(raw_appearance);
    const CandidateMetrics metrics = ResolveCandidateMetrics(appearance);
    const int effective_dpi = dpi <= 0 ? 96 : dpi;
    const auto S = [effective_dpi](int v) { return ScaleDip(v, effective_dpi); };

    CandidateLayoutResult result{};
    result.has_pager = page_count > 1;

    const int panel_pad = S(metrics.panel_padding);
    const int item_height = S(metrics.item_height);
    const int item_pad_x = S(metrics.item_padding_x);
    const int item_gap = S(metrics.item_gap);
    const int index_gap = S(metrics.index_gap);
    const int comment_gap = S(metrics.comment_gap);
    const int divider_thickness = (std::max)(1, S(1));

    const int max_work_width =
        work_area.width() > 0 ? work_area.width() : S(1280);
    const int max_work_height =
        work_area.height() > 0 ? work_area.height() : S(720);

    if (appearance.layout == CandidateLayoutDirection::Horizontal) {
        const int min_item_w = S(metrics.min_item_width);
        const int max_item_w = S(metrics.max_item_width);
        const int pager_w = result.has_pager ? S(metrics.pager_width) : 0;

        std::vector<int> item_widths;
        item_widths.reserve(measures.size());
        for (const auto &m : measures) {
            const int candidate_w =
                item_pad_x * 2 + index_gap + m.number_width + m.text_width;
            int full_w = candidate_w;
            if (m.comment_width > 0) {
                full_w += comment_gap + m.comment_width;
            }
            // Limit the extra space for comments, but keep the full candidate
            // when it fits. The row budget below handles narrow work areas.
            const int bounded_candidate = (std::min)(candidate_w, max_work_width);
            item_widths.push_back(
                (std::max)({min_item_w, bounded_candidate,
                            (std::min)(full_w, max_item_w)}));
        }

        const int gaps =
            item_gap * static_cast<int>(item_widths.empty() ? 0 : item_widths.size() - 1);
        const int fixed = panel_pad * 2 + gaps + pager_w;
        const int available = (std::max)(0, max_work_width - fixed);
        const int primary_floor = (std::max)(min_item_w, (available * 45) / 100);
        while (std::accumulate(item_widths.begin(), item_widths.end(), 0) > available) {
            auto widest = item_widths.size() > 1
                              ? std::max_element(item_widths.begin() + 1, item_widths.end())
                              : item_widths.end();
            const int secondary_floor =
                (item_widths.size() > 1 && item_widths[0] > primary_floor)
                    ? (std::max)(min_item_w, available / static_cast<int>(item_widths.size()))
                    : min_item_w;
            if (widest == item_widths.end() || *widest <= secondary_floor) {
                widest = std::max_element(item_widths.begin(), item_widths.end());
                if (widest == item_widths.end() || *widest <= min_item_w) break;
            }
            *widest = (std::max)(min_item_w, *widest - S(8));
        }

        const int total_items_w =
            std::accumulate(item_widths.begin(), item_widths.end(), 0);
        result.width = (std::min)(max_work_width, fixed + total_items_w);
        result.height = panel_pad * 2 + item_height;

        const int pager_left = result.has_pager ? result.width - pager_w : result.width;
        result.item_rects.reserve(item_widths.size());
        int x = panel_pad;
        for (int w : item_widths) {
            const int right = (std::min)(pager_left, x + w);
            result.item_rects.push_back(
                LayoutRect{x, panel_pad, (std::max)(x, right), result.height - panel_pad});
            x = right + item_gap;
        }

        if (result.has_pager) {
            const int div_inset = (std::min)(S(11), (std::max)(panel_pad, result.height / 4));
            result.pager_divider_rect = LayoutRect{
                pager_left, div_inset, pager_left + divider_thickness,
                (std::max)(div_inset + 1, result.height - div_inset)};
            const int quarter = pager_w / 4;
            result.pager_prev_rect = LayoutRect{pager_left, 0, pager_left + quarter, result.height};
            result.pager_label_rect =
                LayoutRect{result.pager_prev_rect.right, 0, result.width - quarter, result.height};
            result.pager_next_rect =
                LayoutRect{result.pager_label_rect.right, 0,
                           (std::max)(result.pager_label_rect.right, result.width - panel_pad),
                           result.height};
        }
    } else {
        // Vertical layout: stacked rows with optional bottom pager row.
        const int min_vert_w = S(metrics.min_vertical_width);
        const int max_vert_w = S(metrics.max_vertical_width);
        const int pager_w = S(metrics.pager_width);
        const int pager_h = result.has_pager ? S(metrics.pager_height) : 0;

        int desired_content_w = min_vert_w;
        int longest_candidate_w = 0;
        for (const auto &m : measures) {
            const int candidate_w =
                item_pad_x * 2 + index_gap + m.number_width + m.text_width;
            longest_candidate_w = (std::max)(longest_candidate_w, candidate_w);
            int full_w = candidate_w;
            if (m.comment_width > 0) {
                full_w += comment_gap + m.comment_width;
            }
            desired_content_w = (std::max)(desired_content_w, full_w);
        }
        if (result.has_pager) {
            desired_content_w = (std::max)(desired_content_w, pager_w);
        }
        const int max_content_cap =
            (std::max)(min_vert_w, max_work_width - panel_pad * 2);
        const int soft_cap = (std::max)(max_vert_w, longest_candidate_w);
        const int content_w =
            (std::min)(max_content_cap, (std::min)(desired_content_w, soft_cap));

        result.width = (std::min)(max_work_width, panel_pad * 2 + content_w);

        const int item_count = static_cast<int>(measures.size());
        const int items_h =
            item_count * item_height +
            (item_count > 1 ? (item_count - 1) * item_gap : 0);
        const int pager_block_h =
            result.has_pager ? (item_gap + divider_thickness + pager_h) : 0;
        result.height =
            (std::min)(max_work_height, panel_pad * 2 + items_h + pager_block_h);

        result.item_rects.reserve(measures.size());
        int y = panel_pad;
        const int items_limit_y =
            result.height - panel_pad - pager_block_h;
        for (size_t i = 0; i < measures.size(); ++i) {
            const int bottom = (std::min)(items_limit_y, y + item_height);
            result.item_rects.push_back(
                LayoutRect{panel_pad, y, result.width - panel_pad, (std::max)(y, bottom)});
            y = bottom + item_gap;
        }

        if (result.has_pager) {
            const int div_y = result.height - panel_pad - pager_h - divider_thickness;
            const int inset = S(8);
            result.pager_divider_rect = LayoutRect{
                panel_pad + inset, div_y,
                (std::max)(panel_pad + inset + 1, result.width - panel_pad - inset),
                div_y + divider_thickness};
            const int row_top = div_y + divider_thickness;
            const int row_bottom = result.height - panel_pad;
            const int button_w = (std::max)(S(24), (result.width - panel_pad * 2) / 4);
            result.pager_prev_rect =
                LayoutRect{panel_pad, row_top, panel_pad + button_w, row_bottom};
            result.pager_next_rect =
                LayoutRect{result.width - panel_pad - button_w, row_top,
                           result.width - panel_pad, row_bottom};
            result.pager_label_rect =
                LayoutRect{result.pager_prev_rect.right, row_top,
                           result.pager_next_rect.left, row_bottom};
        }
    }

    // Position relative to anchor and clamp within work area.
    int x = anchor.x;
    int y = anchor.y;
    if (work_area.width() > 0 && work_area.height() > 0) {
        const int max_x = (std::max)(work_area.left, work_area.right - result.width);
        x = std::clamp(x, work_area.left, max_x);
        if (y + result.height > work_area.bottom) {
            y = (std::max)(work_area.top,
                           anchor.y - result.height - S(caret_flip_offset_dip));
        }
        const int max_y = (std::max)(work_area.top, work_area.bottom - result.height);
        y = std::clamp(y, work_area.top, max_y);
    }
    result.window_rect = LayoutRect{x, y, x + result.width, y + result.height};
    return result;
}

CandidateHitResult HitTestCandidateLayout(
    const CandidateLayoutResult &layout, int x, int y) {
    for (size_t i = 0; i < layout.item_rects.size(); ++i) {
        if (layout.item_rects[i].Contains(x, y)) {
            return CandidateHitResult{CandidateHitKind::Item, i};
        }
    }
    if (layout.has_pager) {
        if (layout.pager_prev_rect.Contains(x, y)) {
            return CandidateHitResult{CandidateHitKind::PrevPage, 0};
        }
        if (layout.pager_next_rect.Contains(x, y)) {
            return CandidateHitResult{CandidateHitKind::NextPage, 0};
        }
    }
    return CandidateHitResult{CandidateHitKind::None, 0};
}

}  // namespace fengyu

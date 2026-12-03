#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace fengyu {

enum class CandidateLayoutDirection {
    Horizontal = 0,
    Vertical = 1,
};

enum class CandidateDensity {
    Compact = 0,
    Standard = 1,
    Relaxed = 2,
};

struct CandidateAppearance {
    std::wstring chinese_font = L"Microsoft YaHei UI";
    std::wstring english_font = L"Segoe UI";
    CandidateLayoutDirection layout = CandidateLayoutDirection::Horizontal;
    CandidateDensity density = CandidateDensity::Standard;
    int corner_radius = 8;   // device-independent pixels, clamped [0, 20]
    int panel_padding = 4;   // device-independent pixels, clamped [0, 16]
};

struct CandidateMetrics {
    int panel_padding = 4;
    int corner_radius = 8;
    int highlight_radius = 5;
    int item_height = 30;
    int item_padding_x = 8;
    int item_gap = 2;
    int index_gap = 5;
    int comment_gap = 6;
    int min_item_width = 40;
    int max_item_width = 240;
    int min_vertical_width = 140;
    int max_vertical_width = 360;
    int pager_width = 76;
    int pager_height = 28;
    int primary_font_size = 19;
    int secondary_font_size = 15;
    int arrow_font_size = 18;
};

constexpr int kMinCornerRadius = 0;
constexpr int kMaxCornerRadius = 20;
constexpr int kDefaultCornerRadius = 8;
constexpr int kMinPanelPadding = 0;
constexpr int kMaxPanelPadding = 16;
constexpr int kDefaultPanelPadding = 4;

int ClampCornerRadius(int radius);
int ClampPanelPadding(int padding);
CandidateAppearance NormalizeCandidateAppearance(CandidateAppearance appearance);
CandidateMetrics ResolveCandidateMetrics(const CandidateAppearance &appearance);

enum class FontScript {
    English = 0,
    Chinese = 1,
};

struct FontRun {
    size_t offset = 0;
    size_t length = 0;
    FontScript script = FontScript::Chinese;
};

// Returns true for ASCII printable characters and Latin-1 / Latin Extended
// code points that should render with the configured English font.
bool IsEnglishFontCodePoint(uint32_t code_point);

// Splits a wide string into contiguous runs for dual-font measurement/drawing.
// Never splits UTF-16 surrogate pairs when sizeof(wchar_t) == 2.
std::vector<FontRun> SplitFontRuns(std::wstring_view text);

struct LayoutPoint {
    int x = 0;
    int y = 0;
};

struct LayoutRect {
    int left = 0;
    int top = 0;
    int right = 0;
    int bottom = 0;

    int width() const { return right - left; }
    int height() const { return bottom - top; }
    bool Contains(int x, int y) const {
        return x >= left && x < right && y >= top && y < bottom;
    }
};

struct CandidateItemMeasure {
    int number_width = 0;   // physical px
    int text_width = 0;     // physical px
    int comment_width = 0;  // physical px (0 if no comment)
};

struct CandidateLayoutResult {
    LayoutRect window_rect{};
    int width = 0;
    int height = 0;
    std::vector<LayoutRect> item_rects;
    bool has_pager = false;
    LayoutRect pager_divider_rect{};
    LayoutRect pager_prev_rect{};
    LayoutRect pager_label_rect{};
    LayoutRect pager_next_rect{};
};

enum class CandidateHitKind {
    None = 0,
    Item = 1,
    PrevPage = 2,
    NextPage = 3,
};

struct CandidateHitResult {
    CandidateHitKind kind = CandidateHitKind::None;
    size_t index = 0;
};

int ScaleDip(int value, int dpi);

CandidateLayoutResult ComputeCandidateLayout(
    const CandidateAppearance &appearance,
    int dpi,
    const std::vector<CandidateItemMeasure> &measures,
    size_t page_count,
    const LayoutRect &work_area,
    const LayoutPoint &anchor,
    int caret_flip_offset_dip = 24);

CandidateHitResult HitTestCandidateLayout(
    const CandidateLayoutResult &layout, int x, int y);

}  // namespace fengyu

#include "graphics.hpp"
#include <dwrite.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdio>
#include <cwchar>
#include <map>
#include <vector>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <optional>
#include <thread>

using Microsoft::WRL::ComPtr;
static constexpr const wchar_t *english = L"Windows Aa 0123";
static constexpr const wchar_t *simplified = L"简体中文菜单";
static constexpr const wchar_t *traditional = L"繁體中文選單";
static constexpr Backend backends[]{Backend::dx9, Backend::dx10, Backend::dx11, Backend::dx12, Backend::vulkan};

static std::string utf8(const std::wstring &text) {
    int count = WideCharToMultiByte(CP_UTF8, 0, text.data(), int(text.size()), nullptr, 0, nullptr, nullptr);
    std::string bytes(count, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text.data(), int(text.size()), bytes.data(), count, nullptr, nullptr);
    return bytes;
}

enum Source { gdi = 1, directwrite = 2, alias = 4 };
struct Family { std::wstring name; unsigned source; };
using Families = std::map<std::wstring, unsigned>;

static void append_family(Families &all, const wchar_t *name, unsigned source) {
    if (name[0] && name[0] != L'@') all[name] |= source;
}

static int CALLBACK gdi_family(const LOGFONTW *face, const TEXTMETRICW *, DWORD, LPARAM context) {
    append_family(*reinterpret_cast<Families *>(context), face->lfFaceName, gdi);
    return 1;
}

class Fonts {
public:
    ComPtr<IDWriteFactory> factory;
    std::vector<Family> families;

    Fonts() {
        Families names;
        HDC screen = GetDC(nullptr);
        LOGFONTW filter{};
        filter.lfCharSet = DEFAULT_CHARSET;
        EnumFontFamiliesExW(screen, &filter, gdi_family, reinterpret_cast<LPARAM>(&names), 0);
        ReleaseDC(nullptr, screen);
        if (SUCCEEDED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_ISOLATED, __uuidof(IDWriteFactory),
                                          reinterpret_cast<IUnknown **>(factory.GetAddressOf())))) {
            ComPtr<IDWriteFontCollection> collection;
            if (SUCCEEDED(factory->GetSystemFontCollection(collection.GetAddressOf(), FALSE))) {
                for (UINT32 i = 0; i < collection->GetFontFamilyCount(); ++i) {
                    ComPtr<IDWriteFontFamily> family;
                    ComPtr<IDWriteLocalizedStrings> localized;
                    if (FAILED(collection->GetFontFamily(i, family.GetAddressOf())) ||
                        FAILED(family->GetFamilyNames(localized.GetAddressOf()))) continue;
                    UINT32 index = 0, length = 0;
                    BOOL exists = FALSE;
                    localized->FindLocaleName(L"en-us", &index, &exists);
                    if (!exists) index = 0;
                    if (FAILED(localized->GetStringLength(index, &length))) continue;
                    std::wstring text(length + 1, L'\0');
                    if (SUCCEEDED(localized->GetString(index, text.data(), length + 1)))
                        append_family(names, text.c_str(), directwrite);
                }
            }
        }
        HKEY replacements = nullptr;
        if (RegOpenKeyExW(HKEY_CURRENT_USER, L"Software\\Wine\\Fonts\\Replacements", 0, KEY_READ, &replacements) == ERROR_SUCCESS) {
            for (DWORD index = 0;; ++index) {
                wchar_t name[512]{};
                DWORD length = ARRAYSIZE(name);
                const auto result = RegEnumValueW(replacements, index, name, &length, nullptr, nullptr, nullptr, nullptr);
                if (result == ERROR_SUCCESS) append_family(names, name, alias);
                else if (result != ERROR_MORE_DATA) break;
            }
            RegCloseKey(replacements);
        }
        for (const auto &[name, source] : names) families.push_back({name, source});
        std::sort(families.begin(), families.end(), [](const Family &a, const Family &b) {
            return _wcsicmp(a.name.c_str(), b.name.c_str()) < 0;
        });
        for (size_t i = families.size(); i > 1; --i) {
            auto &last = families[i - 1];
            auto &previous = families[i - 2];
            if (_wcsicmp(last.name.c_str(), previous.name.c_str()) == 0) {
                previous.source |= last.source;
                families.erase(families.begin() + i - 1);
            }
        }
        if (families.empty()) throw std::runtime_error("Windows reported no font families");
    }
};

class Canvas {
    HDC dc = nullptr;
    HBITMAP bitmap = nullptr;
    HGDIOBJ original = nullptr;
    uint32_t *pixels = nullptr;
    int width, height;

public:
    Canvas(int w, int h) : width(w), height(h) {
        BITMAPINFO info{};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = width;
        info.bmiHeader.biHeight = -height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        dc = CreateCompatibleDC(nullptr);
        bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, reinterpret_cast<void **>(&pixels), nullptr, 0);
        if (!dc || !bitmap) {
            if (bitmap) DeleteObject(bitmap);
            if (dc) DeleteDC(dc);
            throw std::runtime_error("CreateDIBSection failed");
        }
        original = SelectObject(dc, bitmap);
        SetBkMode(dc, TRANSPARENT);
    }

    ~Canvas() {
        SelectObject(dc, original);
        DeleteObject(bitmap);
        DeleteDC(dc);
        for (auto &entry : ui) DeleteObject(entry.second);
    }
    Canvas(const Canvas &) = delete;
    Canvas &operator=(const Canvas &) = delete;

    Image image() {
        GdiFlush();
        for (size_t i = 0; i < size_t(width) * height; ++i) pixels[i] |= 0xff000000u;
        return {pixels, width, height};
    }

    HDC context() const { return dc; }

    static HFONT font(const wchar_t *family, int pixels, int weight = FW_NORMAL) {
        return CreateFontW(-pixels, 0, 0, 0, weight, FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0,
                           ANTIALIASED_QUALITY, DEFAULT_PITCH, family);
    }

    // Only used for the three fixed, short BMP samples. UI labels still use
    // ordinary text layout, including Wine's font linking for localized names.
    struct Run {
        HFONT face = nullptr;
        WORD indices[8]{};
        int count = 0;
        SIZE extent{};
        bool fallback = false;
    };

    static constexpr const wchar_t *samples[]{L"Aa 0123", simplified, traditional};
    std::map<std::pair<std::wstring, int>, HFONT> ui;
    Run substitutes[3]{};
    int sample_size = 0;

    HFONT ui_font(const wchar_t *family, int size, int weight = FW_NORMAL) {
        auto &face = ui[{family, size * 1000 + weight}];
        if (!face) face = font(family, size, weight);
        if (!face) throw std::runtime_error("Could not create UI font");
        return face;
    }

    void label(const std::wstring &text, RECT rect, int size, COLORREF color, int weight = FW_NORMAL, bool ellipsis = false) {
        SelectObject(dc, ui_font(L"Segoe UI", size, weight));
        SetTextColor(dc, color);
        if (ellipsis)
            DrawTextW(dc, text.c_str(), int(text.size()), &rect, DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        else
            ExtTextOutW(dc, rect.left, rect.top, ETO_CLIPPED, &rect, text.c_str(), UINT(text.size()), nullptr);
    }

    bool prepare(Run &run, HFONT face, int column) {
        if (!face || !SelectObject(dc, face)) return false;
        const auto text = samples[column];
        run.face = face;
        run.count = int(wcslen(text));
        if (run.count > int(ARRAYSIZE(run.indices)) ||
            GetGlyphIndicesW(dc, text, run.count, run.indices, GGI_MARK_NONEXISTING_GLYPHS) != DWORD(run.count)) return false;
        for (int i = 0; i < run.count; ++i) {
            if (!run.indices[i] || run.indices[i] == 0xffff) return false;
            // The Chinese samples contain six distinct characters. A repeated
            // placeholder can have a nonzero glyph index on symbol fonts.
            if (column) {
                for (int j = 0; j < i; ++j)
                    if (run.indices[i] == run.indices[j]) return false;
                // Some fonts map CJK code points to distinct, empty outlines.
                const MAT2 identity{{0, 1}, {}, {}, {0, 1}};
                GLYPHMETRICS metrics{};
                if (GetGlyphOutlineW(dc, run.indices[i], GGO_METRICS | GGO_GLYPH_INDEX, &metrics,
                                     0, nullptr, &identity) == GDI_ERROR ||
                    metrics.gmBlackBoxX < UINT(sample_size / 3) ||
                    metrics.gmBlackBoxY < UINT(sample_size / 3)) return false;
            }
        }
        return GetTextExtentPointI(dc, run.indices, run.count, &run.extent) && run.extent.cx > 0 &&
               run.extent.cx <= 200 && (!column || run.extent.cx >= 4 * sample_size) && run.extent.cy > 0 && run.extent.cy <= sample_size * 2;
    }

    Run sample_run(HFONT requested, int column) {
        Run run;
        if (prepare(run, requested, column)) return run;
        Run &backup = substitutes[column];
        if (backup.fallback) return backup;
        const wchar_t *candidates[][5] = {
            {L"Liberation Sans", L"Arial", L"Segoe UI", L"Tahoma", L"Noto Sans CJK SC"},
            {L"Noto Sans CJK SC", L"Microsoft YaHei", L"SimSun", L"Noto Sans CJK TC", L"Microsoft JhengHei"},
            {L"Noto Sans CJK TC", L"Microsoft JhengHei", L"PMingLiU", L"Noto Sans CJK SC", L"Microsoft YaHei"}
        };
        for (auto family : candidates[column]) {
            if (!prepare(backup, ui_font(family, sample_size), column)) continue;
            backup.fallback = true;
            return backup;
        }
        throw std::runtime_error("Missing text coverage. Install English and Chinese fonts");
    }

    template<class Visitor>
    void samples_for(const Family &family, UINT dpi, Visitor visit) {
        const int size = MulDiv(12, dpi, 72);
        if (sample_size != size) {
            for (auto &run : substitutes) run = {};
            sample_size = size;
        }
        // One short-lived font per row. Never retain hundreds of selected
        // faces or recreate the same Chinese fallbacks for every cell.
        // macOS exposes some pictographic families with a Latin charset.
        // Their "A" is an icon even though it has a valid glyph index.
        const auto *name = family.name.c_str();
        const bool icons = !_wcsnicmp(name, L"Wingdings", 9) || !_wcsicmp(name, L"Webdings") ||
                           !_wcsicmp(name, L"Marlett") || !_wcsicmp(name, L"Symbol") ||
                           !_wcsicmp(name, L"Zapf Dingbats");
        HFONT face = icons ? nullptr : font(name, size);
        const auto previous = GetCurrentObject(dc, OBJ_FONT);
        try {
            const bool symbol = face && SelectObject(dc, face) && GetTextCharset(dc) == SYMBOL_CHARSET;
            for (int i = 0; i < 3; ++i) {
                Run run = sample_run(symbol ? nullptr : face, i);
                SelectObject(dc, run.face);
                visit(i, run);
            }
        } catch (...) {
            SelectObject(dc, previous);
            if (face) DeleteObject(face);
            throw;
        }
        SelectObject(dc, previous);
        if (face) DeleteObject(face);
    }

    // Exercise the exact glyph IDs used on screen, including columns using a
    // fallback. Separate cells detect invisible ink and repeated tofu even if
    // the font returns a valid index. This expensive check runs only in audits.
    unsigned check_ink(const Run &run, int column) {
        constexpr int cell = 64;
        PatBlt(dc, 0, 0, width, height, WHITENESS);
        SetTextColor(dc, RGB(0, 0, 0));
        const int y = (height - run.extent.cy) / 2;
        for (int i = 0; i < run.count; ++i) {
            RECT r{i * cell, 0, (i + 1) * cell, height};
            if (!ExtTextOutW(dc, r.left + 8, y, ETO_GLYPH_INDEX | ETO_CLIPPED, &r,
                             reinterpret_cast<const wchar_t *>(&run.indices[i]), 1, nullptr)) return 1;
        }
        GdiFlush();
        uint32_t hashes[8]{};
        unsigned errors = 0;
        for (int i = 0; i < run.count; ++i) {
            if (samples[column][i] == L' ') continue;
            uint32_t hash = 2166136261u;
            bool ink = false;
            for (int row = 0; row < height; ++row) {
                const auto *part = pixels + row * width + i * cell;
                for (int x = 0; x < cell; ++x) {
                    const auto value = part[x] & 0xffffffu;
                    ink |= value != 0xffffffu;
                    hash = (hash ^ value) * 16777619u;
                }
            }
            if (!ink) ++errors;
            if (column) for (int j = 0; j < i; ++j)
                if (hash == hashes[j]) { ++errors; break; }
            hashes[i] = hash;
        }
        return errors;
    }

    void fill(RECT rect, COLORREF color) {
        HBRUSH brush = CreateSolidBrush(color);
        FillRect(dc, &rect, brush);
        DeleteObject(brush);
    }

    static int row_height(UINT dpi) { return dpi > 120 ? 65 : 53; }
    static size_t rows(UINT dpi, int height) { return size_t(std::max(1, (height - 102) / row_height(dpi))); }

    bool page(const Fonts &fonts, Backend backend, size_t index, UINT dpi,
              const std::function<bool()> &cancelled = {}) {
        fill({0, 0, width, height}, RGB(18, 24, 34));
        label(L"WinLift  |  Graphics and fonts", {24, 19, width - 20, 55}, 25, RGB(245, 248, 251), FW_BOLD);
        const auto api = std::string(backend_name(backend));
        std::wstring meta(api.begin(), api.end());
        const size_t shown = rows(dpi, height);
        const size_t pages = (fonts.families.size() + shown - 1) / shown;
        meta += L"   /   " + std::to_wstring(dpi) + L" DPI   /   " + std::to_wstring(fonts.families.size()) +
            L" font families and aliases   /   " + std::to_wstring(index + 1) + L" of " + std::to_wstring(pages);
        label(meta, {25, 56, width - 20, 80}, 17, RGB(143, 198, 223));

        for (size_t row = 0, i = shown * index; row < shown && i < fonts.families.size(); ++row, ++i) {
            if (cancelled && cancelled()) return false;
            const auto &font = fonts.families[i];
            const int h = row_height(dpi);
            const int top = 88 + int(row) * h;
            const int boundary = width / 3;
            if (row % 2 == 0) fill({14, top, width - 14, top + h - 2}, RGB(29, 38, 52));
            const COLORREF ink = RGB(243, 246, 250);
            label(font.name, {25, top + 6, boundary - 4, top + 32}, 16, ink, FW_BOLD, true);
            std::wstring source;
            if (font.source & gdi) source += L"GDI  ";
            if (font.source & directwrite) source += L"DirectWrite  ";
            if (font.source & alias) source += L"Alias  ";
            std::wstring used;
            const int column = (width - boundary - 22) / 3;
            samples_for(font, dpi, [&](int slot, const Run &run) {
                const int x = boundary + column * slot;
                const int y = top + (h - run.extent.cy) / 2;
                RECT clip{x, top, x + column - 2, top + h - 2};
                if (!ExtTextOutW(dc, x + 1, y, ETO_CLIPPED | ETO_GLYPH_INDEX, &clip,
                                 reinterpret_cast<const wchar_t *>(run.indices), run.count, nullptr))
                    throw std::runtime_error("Could not draw font sample");
                if (run.fallback) used += slot == 0 ? L" EN" : slot == 1 ? L" SC" : L" TC";
            });
            if (!used.empty()) source += L" /  Fallback" + used;
            label(source, {25, top + 28, boundary - 2, top + h - 2}, 13, RGB(151, 178, 200));
        }
        label(L"Page Up / Page Down   ·   Mouse wheel   ·   1 DX9   2 DX10   3 DX11   4 DX12   5 Vulkan",
              {24, height - 20, width - 20, height}, 13, RGB(168, 190, 208));
        return true;
    }

    uint32_t glyph(wchar_t character) {
        PatBlt(dc, 0, 0, width, height, WHITENESS);
        SetTextColor(dc, RGB(0, 0, 0));
        TextOutW(dc, 3, 3, &character, 1);
        GdiFlush();
        uint32_t hash = 2166136261U;
        for (size_t i = 0; i < size_t(width) * height; ++i)
            hash = (hash ^ (pixels[i] & 0x00ffffffu)) * 16777619U;
        return hash;
    }
};

class GlyphProbe final : public IDWriteTextRenderer {
public:
    unsigned missing = 0, glyphs = 0;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void **result) override {
        if (iid == __uuidof(IDWriteTextRenderer) || iid == __uuidof(IDWritePixelSnapping) || iid == __uuidof(IUnknown)) {
            *result = static_cast<IDWriteTextRenderer *>(this);
            return S_OK;
        }
        *result = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return 1; }
    ULONG STDMETHODCALLTYPE Release() override { return 1; }
    HRESULT STDMETHODCALLTYPE IsPixelSnappingDisabled(void *, BOOL *off) override { *off = TRUE; return S_OK; }
    HRESULT STDMETHODCALLTYPE GetCurrentTransform(void *, DWRITE_MATRIX *matrix) override {
        *matrix = {1, 0, 0, 1, 0, 0};
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetPixelsPerDip(void *, FLOAT *value) override { *value = 1; return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawGlyphRun(void *, FLOAT, FLOAT, DWRITE_MEASURING_MODE, const DWRITE_GLYPH_RUN *run,
                                          const DWRITE_GLYPH_RUN_DESCRIPTION *, IUnknown *) override {
        glyphs += run->glyphCount;
        for (UINT32 i = 0; i < run->glyphCount; ++i) missing += run->glyphIndices[i] == 0;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawUnderline(void *, FLOAT, FLOAT, const DWRITE_UNDERLINE *, IUnknown *) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawStrikethrough(void *, FLOAT, FLOAT, const DWRITE_STRIKETHROUGH *, IUnknown *) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawInlineObject(void *, FLOAT, FLOAT, IDWriteInlineObject *, BOOL, BOOL, IUnknown *) override { return S_OK; }
};

static unsigned shape(IDWriteFactory *factory, const wchar_t *family, const wchar_t *locale, const wchar_t *sample) {
    if (!factory) return 1;
    ComPtr<IDWriteTextFormat> format;
    auto result = factory->CreateTextFormat(family, nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL,
                                            DWRITE_FONT_STRETCH_NORMAL, 16, locale, format.GetAddressOf());
    if (FAILED(result)) return 1;
    ComPtr<IDWriteTextLayout> layout;
    result = factory->CreateTextLayout(sample, UINT32(wcslen(sample)), format.Get(), 1000, 64, layout.GetAddressOf());
    if (FAILED(result)) return 1;
    GlyphProbe probe;
    result = layout->Draw(nullptr, &probe, 0, 0);
    return FAILED(result) || !probe.glyphs ? 1 : probe.missing;
}

static bool audit_fonts(const Fonts &fonts, UINT dpi) {
    constexpr const wchar_t *required[]{
        L"Segoe UI", L"Tahoma", L"Arial", L"MS Shell Dlg", L"Times New Roman", L"Consolas",
        L"Calibri", L"Cambria", L"Microsoft YaHei UI", L"SimSun", L"SimHei", L"KaiTi",
        L"FangSong", L"Microsoft JhengHei", L"PMingLiU", L"Arial Unicode MS",
        L"Microsoft YaHei UI Bold", L"SimHei_GB2312", L"SimSun_GB2312"
    };
    constexpr const wchar_t *dwrite_required[]{L"Segoe UI", L"Arial Unicode MS", L"Microsoft YaHei UI",
        L"SimSun_GB2312", L"Consolas", L"Times New Roman"};
    constexpr const wchar_t *locales[]{L"en-us", L"zh-cn", L"zh-tw", L"en-us", L"ja-jp", L"ko-kr", L"zh-Hans", L"zh-Hant"};
    const wchar_t *samples[]{english, simplified, traditional, L"Windows 简体繁體",
                             L"日本語のメニュー", L"한글 글꼴 메뉴", simplified, traditional};
    unsigned gdi_pass = 0, dwrite_pass = 0, linked_pass = 0;
    Canvas glyph(100, 90);
    for (auto family : required) {
        HFONT face = Canvas::font(family, MulDiv(17, dpi, 72));
        HGDIOBJ previous = SelectObject(glyph.context(), face);
        wchar_t resolved[LF_FACESIZE]{};
        GetTextFaceW(glyph.context(), LF_FACESIZE, resolved);
        const bool latin = glyph.glyph(L'A') != glyph.glyph(L'B');
        const bool sc = glyph.glyph(L'简') != glyph.glyph(L'国');
        const bool tc = glyph.glyph(L'繁') != glyph.glyph(L'體');
        std::printf("GDI\t%s\t%s\t%d\t%d\t%d\n", utf8(family).c_str(), utf8(resolved).c_str(), latin, sc, tc);
        gdi_pass += latin && sc && tc;
        SelectObject(glyph.context(), previous);
        DeleteObject(face);
    }
    // Test Wine itself, independently of the catalogue's explicit fallback.
    constexpr const wchar_t *symbols[]{L"Marlett", L"Symbol", L"Webdings", L"Wingdings", L"Wingdings 2", L"Wingdings 3"};
    for (auto family : symbols) {
        HFONT face = Canvas::font(family, MulDiv(12, dpi, 72));
        HGDIOBJ previous = SelectObject(glyph.context(), face);
        const bool pass = glyph.glyph(L'简') != glyph.glyph(L'体') && glyph.glyph(L'選') != glyph.glyph(L'單');
        std::printf("LINK\t%s\t%d\n", utf8(family).c_str(), pass);
        linked_pass += pass;
        SelectObject(glyph.context(), previous);
        DeleteObject(face);
    }
    for (auto family : dwrite_required) {
        for (size_t i = 0; i < ARRAYSIZE(locales); ++i) {
            const unsigned missing = shape(fonts.factory.Get(), family, locales[i], samples[i]);
            std::printf("DIRECTWRITE\t%s\t%s\t%u\n", utf8(family).c_str(), utf8(locales[i]).c_str(), missing);
            dwrite_pass += missing == 0;
        }
    }
    Canvas raster(8 * 64, 68);
    unsigned bad_cells = 0, backed = 0, missing = 0;
    for (const auto &family : fonts.families) {
        unsigned flags = 0, errors[3]{};
        raster.samples_for(family, dpi, [&](int slot, const Canvas::Run &run) {
            if (run.fallback) { flags |= 1u << slot; ++backed; }
            errors[slot] = raster.check_ink(run, slot);
            bad_cells += errors[slot] != 0;
        });
        const auto en = shape(fonts.factory.Get(), family.name.c_str(), L"en-us", english);
        const auto sc = shape(fonts.factory.Get(), family.name.c_str(), L"zh-cn", simplified);
        const auto tc = shape(fonts.factory.Get(), family.name.c_str(), L"zh-tw", traditional);
        missing += en + sc + tc;
        std::printf("FONT\t%s\t%u\t%u\t%u\t%u\t%u\t%u\t%u\t%u\n", utf8(family.name).c_str(),
                    family.source, en, sc, tc, flags, errors[0], errors[1], errors[2]);
    }
    std::printf("GLYPH_RESULT cells=%zu fallback=%u bad_cells=%u missing=%u links=%u/%zu\n",
                3 * fonts.families.size(), backed, bad_cells, missing, linked_pass, ARRAYSIZE(symbols));
    std::printf("FONT_RESULT dpi=%u catalogue=%zu gdi=%u/%zu directwrite=%u/%zu\n", dpi, fonts.families.size(),
                gdi_pass, ARRAYSIZE(required), dwrite_pass, ARRAYSIZE(dwrite_required) * ARRAYSIZE(locales));
    return !bad_cells && !missing && linked_pass == ARRAYSIZE(symbols) &&
           gdi_pass == ARRAYSIZE(required) && dwrite_pass == ARRAYSIZE(dwrite_required) * ARRAYSIZE(locales);
}

static LRESULT CALLBACK window_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_DESTROY) { PostQuitMessage(0); return 0; }
    if (message == WM_ERASEBKGND) return 1;
    if (message == WM_KEYDOWN && wparam == VK_ESCAPE) { DestroyWindow(window); return 0; }
    return DefWindowProcW(window, message, wparam, lparam);
}

static HWND make_window() {
    WNDCLASSW behavior{};
    behavior.lpfnWndProc = window_proc;
    behavior.hInstance = GetModuleHandleW(nullptr);
    behavior.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    behavior.lpszClassName = L"WinLiftGraphicsFontTest";
    if (!RegisterClassW(&behavior)) throw std::runtime_error("RegisterClassW failed");
    constexpr DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
    RECT frame{0, 0, 960, 706};
    AdjustWindowRect(&frame, style, FALSE);
    HWND window = CreateWindowExW(0, behavior.lpszClassName, L"WinLift Graphics and Fonts Test", style,
                                  CW_USEDEFAULT, CW_USEDEFAULT, frame.right - frame.left, frame.bottom - frame.top,
                                  nullptr, nullptr, behavior.hInstance, nullptr);
    if (!window) throw std::runtime_error("CreateWindowExW failed");
    return window;
}

static bool parse_backend(const wchar_t *value, Backend &backend) {
    const auto parsed = utf8(value);
    for (auto candidate : backends) {
        if (parsed == backend_name(candidate)) { backend = candidate; return true; }
    }
    return false;
}

// The automated sweeps intentionally keep their synchronous baseline.
class PageCache {
    struct Entry {
        std::unique_ptr<Canvas> canvas;
        size_t index = SIZE_MAX;
        Backend api = Backend::dx11;
        Image image{};
    } slots[3];
    int width, height;
public:
    PageCache(int w, int h) : width(w), height(h) {}

    Image get(const Fonts &fonts, Backend api, size_t index, UINT dpi) {
        auto &slot = slots[index % ARRAYSIZE(slots)];
        if (slot.index == index && slot.api == api) return slot.image;
        if (!slot.canvas) slot.canvas = std::make_unique<Canvas>(width, height);
        slot.index = SIZE_MAX;
        slot.canvas->page(fonts, api, index, dpi);
        slot.image = slot.canvas->image();
        slot.index = index;
        slot.api = api;
        return slot.image;
    }
};

// GDI owns the bitmap on the worker thread. Only immutable pixels cross to
// the UI. Never wait for glyph rasterization while handling a window message.
class PageWorker {
    using Key = std::pair<Backend, int>;
    using Pixels = std::shared_ptr<std::vector<uint32_t>>;
    struct Entry { Key key; Pixels pixels; };
    Entry ready[3]{};
    HWND window;
    std::mutex mutex;
    std::condition_variable changed;
    std::optional<Key> pending, running, wanted;
    std::exception_ptr failure;
    bool stopping = false;
    std::thread worker;

    void run(int width, int height, const Fonts &fonts, UINT dpi) {
        std::unique_ptr<Canvas> canvas;
        Pixels spare;
        std::unique_lock<std::mutex> lock(mutex);
        for (;;) {
            changed.wait(lock, [&]{ return stopping || pending.has_value(); });
            if (stopping) return;
            const Key key = *pending;
            running = key;
            pending.reset();
            lock.unlock();
            Pixels pixels;
            std::exception_ptr error;
            try {
                if (!canvas) canvas = std::make_unique<Canvas>(width, height);
                if (canvas->page(fonts, key.first, key.second, dpi, [&] {
                    std::lock_guard<std::mutex> check(mutex);
                    return stopping || wanted != key;
                })) {
                    const auto image = canvas->image();
                    // Recycle the evicted page only after the presenter releases it.
                    if (!spare || !spare.unique()) spare = std::make_shared<std::vector<uint32_t>>();
                    spare->assign(image.pixels, image.pixels + size_t(width)*height);
                    pixels = std::move(spare);
                }
            } catch (...) {
                error = std::current_exception();
                canvas.reset();
            }
            lock.lock();
            running.reset();
            if (stopping) return;
            // A rapid scroll or API change can replace a request mid-draw.
            if (wanted != key) {
                if (pixels) spare = std::move(pixels);
                continue;
            }
            // A request can change away and back while cancellation propagates.
            if (!pixels && !error) { pending = key; continue; }
            if (pixels) {
                auto &slot = ready[key.second % ARRAYSIZE(ready)];
                spare = std::move(slot.pixels);
                slot = {key, std::move(pixels)};
            }
            failure = error;
            lock.unlock();
            PostMessageW(window, completed, 0, 0);
            lock.lock();
        }
    }

public:
    static constexpr UINT completed = WM_APP + 1;
    PageWorker(HWND hwnd, int w, int h, const Fonts &fonts, UINT dpi)
        : window(hwnd), worker([this,w,h,&fonts,dpi]{ run(w,h,fonts,dpi); }) {}
    ~PageWorker() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            stopping = true;
        }
        changed.notify_one();
        worker.join();
    }

    std::shared_ptr<const std::vector<uint32_t>> request(Backend api, int index, bool speculative = false) {
        std::lock_guard<std::mutex> lock(mutex);
        const Key key{api, index};
        if (failure && wanted == key && !speculative) {
            auto error = failure;
            failure = nullptr;
            std::rethrow_exception(error);
        }
        failure = nullptr;
        wanted = key;
        pending.reset();
        const auto &slot = ready[index % ARRAYSIZE(ready)];
        if (slot.pixels && slot.key == key) return slot.pixels;
        if (running != key) {
            pending = key;
            changed.notify_one();
        }
        return {};
    }
};

static void interactive(HWND window, int width, int height, const Fonts &fonts, Backend backend, UINT dpi, size_t pages) {
    std::unique_ptr<Graphics> renderer;
    PageWorker cache(window, width, height, fonts, dpi);
    constexpr UINT_PTR prefetch = 1;
    int page = 0, direction = 1, wheel = 0;
    bool redraw = true, waiting = false;
    do {
        if (redraw) {
            redraw = false;
            waiting = false;
            KillTimer(window, prefetch);
            try {
                if (!renderer) {
                    renderer = make_graphics(backend, window, width, height);
                    SetWindowTextW(window, L"WinLift Graphics and Fonts Test");
                }
                if (const auto pixels = cache.request(backend, page)) {
                    renderer->frame({pixels->data(), width, height}, false);
                    if (page + direction >= 0 && page + direction < int(pages))
                        SetTimer(window, prefetch, 12, nullptr);
                } else waiting = true;
            } catch (const std::exception &error) {
                renderer.reset();
                std::string message = error.what();
                std::wstring title = L"Graphics test failed  |  " + std::wstring(message.begin(), message.end()) +
                    L"  |  Press 1–5 to switch APIs";
                SetWindowTextW(window, title.c_str());
            }
        }
        MSG event{};
        if (GetMessageW(&event, nullptr, 0, 0) <= 0) break;
        if (event.message == PageWorker::completed) {
            redraw = waiting;
            continue;
        }
        if (event.message == WM_TIMER && event.wParam == prefetch) {
            KillTimer(window, prefetch);
            const int next = page + direction;
            if (!waiting && renderer && next >= 0 && next < int(pages) && GetForegroundWindow() == window && !IsIconic(window)) {
                cache.request(backend, next, true);
            }
            continue;
        }
        if (event.message == WM_KEYDOWN && event.wParam >= '1' && event.wParam <= '5') {
            const auto requested = backends[event.wParam - '1'];
            if (requested != backend || !renderer) {
                backend = requested;
                renderer.reset();
                redraw = true;
            }
        } else if (event.message == WM_MOUSEWHEEL ||
                   (event.message == WM_KEYDOWN && (event.wParam == VK_PRIOR || event.wParam == VK_NEXT))) {
            int steps = event.wParam == VK_PRIOR ? -1 : 1;
            if (event.message == WM_MOUSEWHEEL) {
                // Accumulate precise trackpad deltas. Render only the final
                // destination of an input burst, not each queued intermediate page.
                wheel -= GET_WHEEL_DELTA_WPARAM(event.wParam);
                MSG next{};
                for (int i = 0; i < 64 && PeekMessageW(&next, nullptr, 0, 0, PM_NOREMOVE) &&
                     next.hwnd == window && next.message == WM_MOUSEWHEEL; ++i) {
                    if (!PeekMessageW(&next, window, WM_MOUSEWHEEL, WM_MOUSEWHEEL, PM_REMOVE)) break;
                    if (next.message == WM_QUIT) return;
                    wheel -= GET_WHEEL_DELTA_WPARAM(next.wParam);
                }
                steps = wheel / WHEEL_DELTA;
                wheel %= WHEEL_DELTA;
            } else wheel = 0;
            const int target = std::clamp(page + steps, 0, int(pages) - 1);
            if (target != page) {
                direction = target > page ? 1 : -1;
                page = target;
                redraw = true;
            }
            continue;
        } else if (event.message == WM_SIZE && event.wParam == SIZE_RESTORED) {
            redraw = true;
        }
        TranslateMessage(&event);
        DispatchMessageW(&event);
    } while (IsWindow(window));
}

int wmain(int argc, wchar_t **argv) {
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    Backend backend = Backend::dx11;
    bool batch = false, fonts_only = false, browse = false;
    for (int i = 1; i < argc; ++i) {
        std::wstring argument = argv[i];
        if (argument == L"--backend" && i + 1 < argc && parse_backend(argv[i + 1], backend)) ++i;
        else if (argument == L"--batch") batch = true;
        else if (argument == L"--browse-benchmark") browse = true;
        else if (argument == L"--fonts-only") fonts_only = true;
        else {
            std::fprintf(stderr, "Usage: WinLiftGraphicsTest [--backend dx9|dx10|dx11|dx12|vulkan] [--batch|--fonts-only|--browse-benchmark]\n");
            return 2;
        }
    }

    if (int(batch) + int(browse) + int(fonts_only) > 1) return 2;
    UINT dpi = 0;
    size_t completed = 0, pages = 0;
    try {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        HWND window = make_window();
        dpi = GetDpiForWindow(window);
        std::printf("START dpi=%u arch=%zu desktop=%dx%d\n", dpi, sizeof(void *) * 8,
                    GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN));
        const Fonts fonts;
        if (fonts_only) return audit_fonts(fonts, dpi) ? 0 : 1;

        ShowWindow(window, (batch || browse) ? SW_SHOWNOACTIVATE : SW_SHOW);
        UpdateWindow(window);
        RECT client{};
        GetClientRect(window, &client);
        const auto rows = Canvas::rows(dpi, client.bottom);
        pages = (fonts.families.size() + rows - 1) / rows;
        if (!batch && !browse) {
            interactive(window, client.right, client.bottom, fonts, backend, dpi, pages);
            return 0;
        }
        PageCache cache(client.right, client.bottom);
        auto graphics = make_graphics(backend, window, client.right, client.bottom);
        std::printf("DEVICE api=%s width=%ld height=%ld families=%zu pages=%zu\n",
                    backend_name(backend), client.right, client.bottom, fonts.families.size(), pages);
        for (; completed < pages; ++completed) {
            MSG pending{};
            while (PeekMessageW(&pending, nullptr, 0, 0, PM_REMOVE)) {
                if (pending.message == WM_QUIT) throw std::runtime_error("Test window closed");
                TranslateMessage(&pending);
                DispatchMessageW(&pending);
            }
            using Clock = std::chrono::steady_clock;
            const auto start = Clock::now();
            const auto image = cache.get(fonts, backend, completed, dpi);
            const auto middle = Clock::now();
            graphics->frame(image, batch);
            const auto end = Clock::now();
            std::printf("PAGE %zu %.3f %.3f\n", completed + 1,
                        std::chrono::duration<double, std::milli>(middle - start).count(),
                        std::chrono::duration<double, std::milli>(end - start).count());
        }
        std::printf("%s_RESULT api=%s dpi=%u pages=%zu/%zu status=PASS\n",
                    batch ? "GRAPHICS" : "BROWSE", backend_name(backend), dpi, completed, pages);
        return 0;
    } catch (const std::exception &error) {
        std::fprintf(stderr, "GRAPHICS_RESULT api=%s dpi=%u pages=%zu/%zu status=FAIL stage=%s\n",
                     backend_name(backend), dpi, completed, pages, error.what());
        return 1;
    }
}

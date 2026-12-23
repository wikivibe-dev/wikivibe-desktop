//! Direct2D into a premultiplied DIB. The compositor retains the finished
//! pixels, including transparent corners. Moving the window needs no redraw.
use std::{borrow::Cow, ptr};
use windows::{
    Win32::{
        Foundation::{COLORREF, E_FAIL, E_OUTOFMEMORY, HWND, POINT, RECT, SIZE},
        Graphics::{
            Direct2D::{Common::*, *},
            DirectWrite::*,
            Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM,
            Gdi::*,
            Imaging::*,
        },
        System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance},
        UI::{
            Shell::SHCreateMemStream,
            WindowsAndMessaging::{ULW_ALPHA, UpdateLayeredWindow},
        },
    },
    core::{Error, Result, w},
};

use super::{
    View, WidgetValue,
    geometry::{Display, Frame, HEIGHT, WIDTH},
};

struct Surface {
    dc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
}

impl Surface {
    fn new(size: SIZE) -> Result<Self> {
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: size.cx,
                biHeight: -size.cy,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        unsafe {
            let mut bits = ptr::null_mut();
            let bitmap = CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, None, 0)?;
            let dc = CreateCompatibleDC(None);
            if dc.is_invalid() {
                let _ = DeleteObject(bitmap.into());
                return Err(E_OUTOFMEMORY.into());
            }
            let previous = SelectObject(dc, bitmap.into());
            if previous.is_invalid() {
                let _ = DeleteDC(dc);
                let _ = DeleteObject(bitmap.into());
                return Err(E_FAIL.into());
            }
            Ok(Self {
                dc,
                bitmap,
                previous,
            })
        }
    }

    fn show(&self, hwnd: HWND, frame: Frame) -> Result<()> {
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: 255,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        unsafe {
            UpdateLayeredWindow(
                hwnd,
                None,
                Some(&frame.origin),
                Some(&frame.size),
                Some(self.dc),
                Some(&POINT::default()),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            )
        }
    }
}

impl Drop for Surface {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.dc, self.previous);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(super) struct Palette {
    paper: u32,
    keyline: u32,
    ink: u32,
    accent: u32,
    secondary: u32,
    hover: u32,
}

impl Palette {
    pub fn for_theme(theme: &str) -> Self {
        let (paper, keyline, ink, accent, secondary, hover) = match theme {
            "light" => (0xffffff, 0xc9cbd0, 0x1b1d20, 0x086953, 0x5d6269, 0xf1f8f6),
            "gray" => (0x404347, 0x696d73, 0xf5f6f7, 0x86dcc4, 0xd0d4da, 0x454c4e),
            _ => (0x242629, 0x4a4e52, 0xf5f6f7, 0x86dcc4, 0xb6bbc1, 0x2a3031),
        };
        Self {
            paper,
            keyline,
            ink,
            accent,
            secondary,
            hover,
        }
    }
}

fn color(rgb: u32) -> D2D1_COLOR_F {
    let channel = |shift: u32| ((rgb >> shift) & 255) as f32 / 255.0;
    D2D1_COLOR_F {
        r: channel(16),
        g: channel(8),
        b: channel(0),
        a: 1.0,
    }
}

fn rect(left: f32, top: f32, right: f32, bottom: f32) -> D2D_RECT_F {
    D2D_RECT_F {
        left,
        top,
        right,
        bottom,
    }
}

fn rounded(rect: D2D_RECT_F, radius: f32) -> D2D1_ROUNDED_RECT {
    D2D1_ROUNDED_RECT {
        rect,
        radiusX: radius,
        radiusY: radius,
    }
}

fn logo(target: &ID2D1DCRenderTarget) -> Result<ID2D1Bitmap> {
    unsafe {
        let wic: IWICImagingFactory =
            CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)?;
        let stream =
            SHCreateMemStream(Some(crate::ICON_PNG)).ok_or_else(|| Error::from(E_OUTOFMEMORY))?;
        let decoder =
            wic.CreateDecoderFromStream(&stream, ptr::null(), WICDecodeMetadataCacheOnLoad)?;
        let pixels = WICConvertBitmapSource(&GUID_WICPixelFormat32bppPBGRA, &decoder.GetFrame(0)?)?;
        let scaled = wic.CreateBitmapScaler()?;
        scaled.Initialize(&pixels, 52, 52, WICBitmapInterpolationModeFant)?;
        target.CreateBitmapFromWicBitmap(&scaled, None)
    }
}

pub(super) struct Painter {
    target: ID2D1DCRenderTarget,
    brush: ID2D1SolidColorBrush,
    logo: ID2D1Bitmap,
    write: IDWriteFactory,
    title: IDWriteTextFormat,
    value: IDWriteTextFormat,
    label: IDWriteTextFormat,
    amount: IDWriteTextFormat,
    model: IDWriteTextFormat,
    heading: IDWriteTextFormat,
    chevron: IDWriteTextFormat,
}

const PAD: f32 = 14.0;
const ROW: f32 = 25.0;
const ACTION: f32 = 38.0;
const INSET: f32 = 8.0;
const MODEL: f32 = 218.0;
// Two lines at 13 DIP. Longer IDs are available in full in the catalog.
const MODEL_HEIGHT: f32 = 36.0;
const TPS: f32 = 60.0;
const TTFT: f32 = 78.0;

fn utf16<'a>(text: &str, buffer: &'a mut [u16]) -> Cow<'a, [u16]> {
    if text.len() > buffer.len() {
        return Cow::Owned(text.encode_utf16().collect());
    }
    let mut used = 0;
    for unit in text.encode_utf16() {
        buffer[used] = unit;
        used += 1;
    }
    Cow::Borrowed(&buffer[..used])
}

impl Painter {
    pub fn new() -> Result<Self> {
        unsafe {
            let factory: ID2D1Factory = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)?;
            let target = factory.CreateDCRenderTarget(&D2D1_RENDER_TARGET_PROPERTIES {
                r#type: D2D1_RENDER_TARGET_TYPE_SOFTWARE,
                pixelFormat: D2D1_PIXEL_FORMAT {
                    format: DXGI_FORMAT_B8G8R8A8_UNORM,
                    alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                },
                ..Default::default()
            })?;
            target.SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
            let write: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
            let font =
                |family: windows::core::PCWSTR, size, weight, align| -> Result<IDWriteTextFormat> {
                    let format = write.CreateTextFormat(
                        family,
                        None,
                        weight,
                        DWRITE_FONT_STYLE_NORMAL,
                        DWRITE_FONT_STRETCH_NORMAL,
                        size,
                        w!("en-US"),
                    )?;
                    format.SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP)?;
                    format.SetTextAlignment(align)?;
                    format.SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER)?;
                    format.SetTrimming(
                        &DWRITE_TRIMMING {
                            granularity: DWRITE_TRIMMING_GRANULARITY_CHARACTER,
                            ..Default::default()
                        },
                        &write.CreateEllipsisTrimmingSign(&format)?,
                    )?;
                    Ok(format)
                };
            let ui = w!("Segoe UI");
            let normal = DWRITE_FONT_WEIGHT_NORMAL;
            let bold = DWRITE_FONT_WEIGHT_SEMI_BOLD;
            let left = DWRITE_TEXT_ALIGNMENT_LEADING;
            let right = DWRITE_TEXT_ALIGNMENT_TRAILING;
            let model = font(ui, 13.0, normal, left)?;
            model.SetWordWrapping(DWRITE_WORD_WRAPPING_EMERGENCY_BREAK)?;
            Ok(Self {
                brush: target.CreateSolidColorBrush(&color(0), None)?,
                logo: logo(&target)?,
                target,
                title: font(ui, 14.0, bold, left)?,
                value: font(ui, 16.0, bold, right)?,
                label: font(ui, 13.0, normal, left)?,
                amount: font(ui, 13.5, bold, right)?,
                heading: font(ui, 12.0, normal, right)?,
                chevron: font(w!("Segoe Fluent Icons"), 11.0, normal, right)?,
                model,
                write,
            })
        }
    }

    fn ink(&self, rgb: u32) -> &ID2D1SolidColorBrush {
        unsafe {
            self.brush.SetColor(&color(rgb));
        }
        &self.brush
    }

    fn text(&self, text: &str, format: &IDWriteTextFormat, area: D2D_RECT_F, rgb: u32) {
        let mut buffer = [0; 128];
        unsafe {
            self.target.DrawText(
                &utf16(text, &mut buffer),
                format,
                &area,
                self.ink(rgb),
                D2D1_DRAW_TEXT_OPTIONS_CLIP,
                DWRITE_MEASURING_MODE_NATURAL,
            );
        }
    }

    fn layout(
        &self,
        text: &str,
        format: &IDWriteTextFormat,
        width: f32,
        height: f32,
    ) -> Result<(IDWriteTextLayout, DWRITE_TEXT_METRICS)> {
        let mut buffer = [0; 256];
        let mut metrics = DWRITE_TEXT_METRICS::default();
        unsafe {
            let layout =
                self.write
                    .CreateTextLayout(&utf16(text, &mut buffer), format, width, height)?;
            layout.GetMetrics(&mut metrics)?;
            Ok((layout, metrics))
        }
    }

    fn draw_layout(&self, layout: &IDWriteTextLayout, x: f32, y: f32, rgb: u32) {
        let mut origin = D2D1_POINT_DESCRIPTION::default().point;
        origin.X = x;
        origin.Y = y;
        unsafe {
            self.target
                .DrawTextLayout(origin, layout, self.ink(rgb), D2D1_DRAW_TEXT_OPTIONS_CLIP);
        }
    }

    pub fn paint_edge(&self, hwnd: HWND, frame: Frame, view: &View) -> Result<()> {
        let p = view.palette;
        let (text, font, stale) = match &view.value {
            WidgetValue::Status(text) => (*text, &self.amount, false),
            WidgetValue::Balance { amount, stale } => (amount.as_str(), &self.value, *stale),
        };
        let start = 40.0;
        let end = WIDTH - 12.0;
        let right = if stale { end - 10.0 } else { end };
        let (value, metrics) = self.layout(text, font, right - start, HEIGHT)?;
        self.paint(hwnd, frame, WIDTH, HEIGHT, p, || {
            unsafe {
                self.target.DrawBitmap(
                    &self.logo,
                    Some(&rect(8.0, 8.0, 32.0, 32.0)),
                    1.0,
                    D2D1_BITMAP_INTERPOLATION_MODE_LINEAR,
                    None,
                );
            }
            // A long balance can use the wordmark's space, never the logo or stale marker.
            if metrics.left >= 66.0 {
                self.text(
                    "WikiVibe",
                    &self.title,
                    rect(start, 0.0, start + 60.0, HEIGHT),
                    p.ink,
                );
            }
            self.draw_layout(&value, start, 0.0, p.accent);
            if stale {
                self.text("*", &self.value, rect(right, 0.0, end, HEIGHT), p.accent);
            }
        })
    }

    pub fn paint_popup(
        &self,
        hwnd: HWND,
        display: Display,
        edge: Frame,
        view: &View,
        hot: bool,
    ) -> Result<()> {
        let d = &view.details;
        let mut p = view.palette;
        if hot {
            p.paper = p.hover;
            p.keyline = p.accent;
        }
        let mut y = INSET;
        let balance = if let WidgetValue::Balance { amount, .. } = &view.value {
            Some(amount.as_str())
        } else {
            None
        };
        let mut height = y + ACTION;
        for present in [balance.is_some(), d.notice.is_some(), d.metric.is_some()] {
            if present {
                height += ROW;
            }
        }
        // Bound each model row instead of shrinking all three columns for a long ID.
        let mut models = Vec::with_capacity(d.speeds.len());
        let width = if !d.speeds.is_empty() {
            height += ROW;
            for speed in &d.speeds {
                let (layout, metrics) = self.layout(&speed.id, &self.model, MODEL, MODEL_HEIGHT)?;
                let row = (metrics.height.ceil().min(MODEL_HEIGHT) + INSET).max(ROW);
                unsafe { layout.SetMaxHeight(row.min(MODEL_HEIGHT))? };
                models.push((layout, row));
                height += row;
            }
            PAD * 2.0 + MODEL + TPS + TTFT
        } else if balance.is_some() {
            256.0
        } else if d.notice.is_some() {
            224.0
        } else {
            WIDTH
        };
        let has_content = height > y + ACTION;
        if has_content {
            height += INSET;
        } else {
            height = ACTION;
        }
        let frame = display.popup(edge, width, height);
        let end = width - PAD;
        self.paint(hwnd, frame, width, height, p, || {
            if let Some(amount) = balance {
                self.text(
                    d.balance_label,
                    &self.title,
                    rect(PAD, y, 92.0, y + ROW),
                    p.ink,
                );
                self.text(amount, &self.value, rect(96.0, y, end, y + ROW), p.accent);
                y += ROW;
            }
            if let Some(notice) = d.notice {
                self.text(notice, &self.label, rect(PAD, y, end, y + ROW), p.secondary);
                y += ROW;
            }
            if let Some(metric) = &d.metric {
                self.text(
                    metric.label,
                    &self.label,
                    rect(PAD, y, 135.0, y + ROW),
                    p.secondary,
                );
                self.text(
                    &metric.value,
                    &self.amount,
                    rect(140.0, y, end, y + ROW),
                    p.ink,
                );
                y += ROW;
            }
            if !models.is_empty() {
                let tps = end - TTFT;
                self.text(
                    d.model_label,
                    &self.label,
                    rect(PAD, y, PAD + MODEL, y + ROW),
                    p.secondary,
                );
                self.text(
                    "TPS",
                    &self.heading,
                    rect(tps - TPS, y, tps, y + ROW),
                    p.secondary,
                );
                self.text(
                    d.ttft_label,
                    &self.heading,
                    rect(tps, y, end, y + ROW),
                    p.secondary,
                );
                y += ROW;
                for ((layout, row), speed) in models.iter().zip(&d.speeds) {
                    let bottom = y + row;
                    self.draw_layout(layout, PAD, y + (row - MODEL_HEIGHT).max(0.0) / 2.0, p.ink);
                    self.text(
                        &speed.tps,
                        &self.amount,
                        rect(tps - TPS + INSET, y, tps, bottom),
                        p.ink,
                    );
                    self.text(
                        &speed.ttft,
                        &self.amount,
                        rect(tps + INSET, y, end, bottom),
                        p.ink,
                    );
                    y = bottom;
                }
            }
            // The entire popup opens the client, not just a button inside it.
            let action = height - ACTION;
            if has_content {
                unsafe {
                    self.target.FillRectangle(
                        &rect(PAD, action, end, action + 1.0),
                        self.ink(view.palette.keyline),
                    );
                }
            }
            self.text(
                d.open,
                &self.title,
                rect(PAD, action, end - 18.0, height),
                p.accent,
            );
            self.text(
                "\u{e76c}",
                &self.chevron,
                rect(end - 16.0, action, end, height),
                p.accent,
            );
        })
    }

    fn paint(
        &self,
        hwnd: HWND,
        frame: Frame,
        width: f32,
        height: f32,
        palette: Palette,
        draw: impl FnOnce(),
    ) -> Result<()> {
        let surface = Surface::new(frame.size)?;
        let bounds = RECT {
            right: frame.size.cx,
            bottom: frame.size.cy,
            ..Default::default()
        };
        let border = rounded(rect(0.5, 0.5, width - 0.5, height - 0.5), 10.0);
        unsafe {
            self.target.BindDC(surface.dc, &bounds)?;
            self.target.SetDpi(96.0 * frame.scale, 96.0 * frame.scale);
            self.target.BeginDraw();
            self.target.Clear(None);
            self.target
                .FillRoundedRectangle(&border, self.ink(palette.paper));
            self.target
                .DrawRoundedRectangle(&border, self.ink(palette.keyline), 1.0, None);
            draw();
            self.target.EndDraw(None, None)?;
        }
        surface.show(hwnd, frame)
    }
}

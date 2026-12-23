use windows::{
    Win32::{
        Foundation::{POINT, RECT, SIZE},
        Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint},
        UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI},
    },
    core::Result,
};

// Only the artwork uses DIPs. Screen points, saved positions and monitor bounds
// are signed physical pixels in the per-monitor aware desktop coordinate space.
pub(super) const WIDTH: f32 = 194.0;
pub(super) const HEIGHT: f32 = 40.0;

pub(super) fn point(x: i32, y: i32) -> POINT {
    POINT { x, y }
}

pub(super) fn unpack(packed: isize) -> POINT {
    point(packed as i16 as i32, (packed >> 16) as i16 as i32)
}

#[derive(Clone, Copy)]
pub(super) struct Display {
    pub work: RECT,
    pub dpi: u32,
}

#[derive(Clone, Copy)]
pub(super) struct Frame {
    pub origin: POINT,
    pub size: SIZE,
    pub scale: f32,
}

impl Display {
    pub fn at(anchor: POINT) -> Result<Self> {
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        let (mut dpi, mut vertical) = (0, 0);
        unsafe {
            let monitor = MonitorFromPoint(anchor, MONITOR_DEFAULTTONEAREST);
            GetMonitorInfoW(monitor, &mut info).ok()?;
            GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut vertical)?;
        }
        Ok(Self {
            work: info.rcWork,
            dpi,
        })
    }

    pub fn edge(self, anchor: Option<POINT>, zoom: u32) -> Frame {
        let work = self.work;
        let scale = self.dpi as f32 * zoom as f32 / 9600.0;
        let mut edge = fit(work, WIDTH, HEIGHT, scale);
        let margin = (12.0 * self.dpi as f32 / 96.0).round() as i32;
        let p =
            anchor.unwrap_or_else(|| point(work.right - edge.size.cx - margin, work.top + margin));
        edge.place(work, p);
        edge
    }

    pub fn popup(self, edge: Frame, width: f32, height: f32) -> Frame {
        let mut work = self.work;
        let gap = (5.0 * edge.scale).round() as i32;
        let top = edge.origin.y + edge.size.cy + gap;
        let bottom = edge.origin.y - gap;
        let below = work.bottom - top;
        let above = below < (height * edge.scale).round() as i32 && bottom - work.top > below;
        if above {
            work.bottom = bottom;
        } else {
            work.top = top;
        }
        let mut card = fit(work, width, height, edge.scale);
        let x = edge.origin.x + edge.size.cx - card.size.cx;
        let y = if above { bottom - card.size.cy } else { top };
        card.place(self.work, point(x, y));
        card
    }
}

fn fit(work: RECT, width: f32, height: f32, scale: f32) -> Frame {
    let scale = scale
        .min((work.right - work.left).max(1) as f32 / width)
        .min((work.bottom - work.top).max(1) as f32 / height);
    Frame {
        origin: POINT::default(),
        size: SIZE {
            cx: (width * scale).round().max(1.0) as i32,
            cy: (height * scale).round().max(1.0) as i32,
        },
        scale,
    }
}

impl Frame {
    fn place(&mut self, work: RECT, p: POINT) {
        self.origin = point(
            p.x.clamp(work.left, (work.right - self.size.cx).max(work.left)),
            p.y.clamp(work.top, (work.bottom - self.size.cy).max(work.top)),
        );
    }
}

#[derive(Clone, Copy)]
pub(super) struct Press {
    start: POINT,
    grab: POINT,
    dpi: u32,
    threshold: SIZE,
    moved: bool,
}

impl Press {
    pub fn new(start: POINT, grab: POINT, dpi: u32, threshold: SIZE) -> Self {
        Self {
            start,
            grab,
            dpi,
            threshold,
            moved: false,
        }
    }

    // Latch the gesture even if the pointer subsequently returns to its start.
    pub fn dragged(&mut self, cursor: POINT) -> bool {
        self.moved |= self.start.x.abs_diff(cursor.x) >= self.threshold.cx as u32
            || self.start.y.abs_diff(cursor.y) >= self.threshold.cy as u32;
        self.moved
    }

    pub fn origin(self, cursor: POINT, dpi: u32) -> POINT {
        let ratio = dpi as f32 / self.dpi as f32;
        point(
            cursor.x - (self.grab.x as f32 * ratio).round() as i32,
            cursor.y - (self.grab.y as f32 * ratio).round() as i32,
        )
    }
}

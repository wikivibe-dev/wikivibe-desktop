use super::geometry::*;
use windows::Win32::Foundation::{POINT, RECT, SIZE};

#[test]
fn signed_mouse_coordinates_and_a_drag_back_to_start_are_not_a_click() {
    let offset = unpack(0xfff9_ffebu32 as isize);
    assert_eq!(offset, POINT { x: -21, y: -7 });
    let start = point(-1920, -30);
    let mut press = Press::new(start, point(10, 12), 96, SIZE { cx: 4, cy: 5 });
    assert!(!press.dragged(point(-1923, -26)));
    assert!(press.dragged(point(-1924, -30)));
    assert!(press.dragged(start));
    assert_eq!(press.origin(point(80, 145), 144), point(65, 127));
}

#[test]
fn a_vertical_drag_can_first_cross_the_threshold_on_release() {
    let mut press = Press::new(point(4, 8), point(1, 2), 96, SIZE { cx: 6, cy: 4 });
    assert!(press.dragged(point(4, 4)));
}

#[test]
fn removed_monitor_position_and_hover_stay_in_the_negative_work_area() {
    let display = Display {
        work: RECT {
            left: -1920,
            top: -900,
            right: -40,
            bottom: -40,
        },
        dpi: 144,
    };
    let edge = display.edge(Some(point(2500, 1000)), 150);
    assert_eq!(edge.origin.x + edge.size.cx, -40);
    assert_eq!(edge.origin.y + edge.size.cy, -40);
    let popup = display.popup(edge, 380.0, 170.0);
    assert!(popup.origin.y + popup.size.cy < edge.origin.y);
    assert_eq!(popup.origin.x + popup.size.cx, -40);
    assert!(popup.origin.y >= -900);
    let edge = display.edge(Some(point(-4000, -1500)), 100);
    assert_eq!(edge.origin, point(-1920, -900));
    let popup = display.popup(edge, 360.0, 120.0);
    assert_eq!(popup.origin.x, -1920);
    assert!(popup.origin.y >= edge.origin.y + edge.size.cy);
}

#[test]
fn user_zoom_composes_with_dpi_even_on_a_small_display() {
    let mut display = Display {
        work: RECT {
            left: 100,
            top: 0,
            right: 900,
            bottom: 600,
        },
        dpi: 144,
    };
    let enlarged = display.edge(None, 100);
    display.dpi = 96;
    assert_eq!(display.edge(None, 150).size, enlarged.size);
    assert!(display.edge(None, 85).size.cy < enlarged.size.cy);
    display.work.right = 300;
    let edge = display.edge(None, 150);
    let popup = display.popup(edge, 380.0, 140.0);
    assert!(edge.origin.x >= 100 && edge.origin.x + edge.size.cx <= 300);
    assert!(popup.origin.x >= 100 && popup.origin.x + popup.size.cx <= 300);
}

// NavigateToString can start with the actual base64 data URI, but its document
// and messages have about:blank as their source. Never grant IPC to data: URLs.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) enum Document {
    #[default]
    Initial,
    Loading(u64),
    Local(u64),
    Failed,
}

fn local(uri: &[u16]) -> bool {
    uri.iter().copied().eq("about:blank".encode_utf16())
}

fn embedded(uri: &[u16], payload: &str) -> bool {
    const PREFIX: &[u8] = b"data:text/html;charset=utf-8;base64,";
    if payload.is_empty() || uri.len() != PREFIX.len() + payload.len() {
        return false;
    }
    let (meta, data) = uri.split_at(PREFIX.len());
    meta.iter()
        .zip(PREFIX)
        .all(|(&c, b)| c < 128 && (c as u8).eq_ignore_ascii_case(b))
        && data.iter().copied().eq(payload.bytes().map(u16::from))
}

impl Document {
    pub(super) fn begin(
        self,
        nav: u64,
        uri: &[u16],
        redirected: bool,
        payload: &str,
    ) -> Option<Self> {
        (self == Self::Initial && !redirected && (local(uri) || embedded(uri, payload)))
            .then_some(Self::Loading(nav))
    }

    pub(super) fn commit(self, nav: u64, error_page: bool) -> Option<Self> {
        (self == Self::Loading(nav) && !error_page).then_some(Self::Local(nav))
    }

    pub(super) fn permits(self, source: &[u16]) -> bool {
        matches!(self, Self::Local(_)) && local(source)
    }

    pub(super) fn failed_navigation(self, nav: u64, success: bool) -> bool {
        self == Self::Loading(nav) || (!success && self == Self::Local(nav))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn uri(value: &str) -> Vec<u16> {
        value.encode_utf16().collect()
    }

    #[test]
    fn only_the_first_local_document_can_use_ipc() {
        let local = uri("about:blank");
        let start = Document::default();
        assert!(!start.permits(&local));
        assert!(start.begin(4, &local, true, "").is_none());
        let loading = start.begin(5, &local, false, "").unwrap();
        assert!(!loading.permits(&local));
        assert!(loading.commit(4, false).is_none());
        assert!(loading.commit(5, true).is_none());
        let page = loading.commit(5, false).unwrap();
        assert!(page.permits(&local));
        assert!(page.begin(6, &local, false, "").is_none());
        assert!(page.commit(6, false).is_none());
        assert!(!Document::Failed.permits(&local));
    }

    #[test]
    fn only_the_generated_data_uri_can_start_navigation_but_never_send_messages() {
        let url = uri("data:text/html;charset=UTF-8;base64,PGgxPkE8L2gxPg==");
        let payload = "PGgxPkE8L2gxPg==";
        let page = Document::Initial
            .begin(8, &url, false, payload)
            .unwrap()
            .commit(8, false)
            .unwrap();
        assert!(page.permits(&uri("about:blank")));
        assert!(!page.permits(&url));
        assert!(page.begin(9, &url, false, payload).is_none());
        assert!(Document::Initial.begin(8, &url, true, payload).is_none());
        assert!(
            Document::Initial
                .begin(8, &url, false, "PGgxPkI8L2gxPg==")
                .is_none()
        );
    }

    #[test]
    fn neither_navigation_nor_messages_accept_a_similar_or_remote_source() {
        let start = Document::default();
        let page = start
            .begin(7, &uri("about:blank"), false, "")
            .unwrap()
            .commit(7, false)
            .unwrap();
        for source in [
            "",
            "about:blank#other",
            "about:blank?url=https://example.com",
            "about:srcdoc",
            "data:text/html,Hello",
            "file:///index.html",
            "https://example.com/about:blank",
        ] {
            assert!(start.begin(8, &uri(source), false, "").is_none());
            assert!(!page.permits(&uri(source)));
        }
    }

    #[test]
    fn cancelling_a_second_navigation_does_not_close_the_original_page() {
        let loading = Document::default()
            .begin(10, &uri("about:blank"), false, "")
            .unwrap();
        assert!(loading.failed_navigation(10, false));
        let page = loading.commit(10, false).unwrap();
        assert!(!page.failed_navigation(10, true));
        assert!(!page.failed_navigation(11, false));
        assert!(page.failed_navigation(10, false));
    }
}

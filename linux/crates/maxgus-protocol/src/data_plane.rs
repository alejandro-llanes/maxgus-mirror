//! Data Plane wire protocol (QUIC Streams 1..N, one per launched Wayland app session).
//!
//! Conforms to `protocol/data-plane.cddl`.

use serde::{Deserialize, Serialize};

use crate::{ProtocolError, decode_cbor_frame, encode_cbor_frame};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DataMessage {
    // Client -> Daemon
    AttachSession(AttachSession),
    AttachInput(AttachSession),
    ConfigureWindow(ConfigureWindow),
    CloseWindow(CloseWindow),
    WindowFocus(WindowFocus),
    PointerMotion(PointerMotion),
    PointerLeave(PointerLeave),
    PointerButton(PointerButton),
    PointerAxis(PointerAxis),
    KeyboardKey(KeyboardKey),
    KeyboardModifiers(KeyboardModifiers),
    SetStreamMode(SetStreamMode),
    // Bidirectional
    ClipboardUpdate(DataClipboardUpdate),
    // Daemon -> Client
    SessionReady(SessionReady),
    WindowOpened(WindowOpened),
    PopupOpened(PopupOpened),
    WindowMetadata(WindowMetadata),
    WindowHints(WindowHints),
    CursorShape(CursorShape),
    WindowClosed(WindowClosed),
    FrameUpdate(FrameUpdate),
    VideoFrame(VideoFrame),
    SessionExited(SessionExited),
    DataError(DataError),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachSession {
    pub session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigureWindow {
    pub surface_id: u32,
    pub width: u32,
    pub height: u32,
    pub scale_factor: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloseWindow {
    pub surface_id: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowFocus {
    pub surface_id: u32,
    pub focused: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PointerMotion {
    pub surface_id: u32,
    pub x_fixed: i32,
    pub y_fixed: i32,
    pub time_ms: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PointerLeave {
    pub surface_id: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DataClipboardUpdate {
    pub mime_type: String,
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowHints {
    pub surface_id: u32,
    pub min_width: u32,
    pub min_height: u32,
    pub max_width: u32,
    pub max_height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PointerButton {
    pub surface_id: u32,
    pub button: u32,
    pub pressed: bool,
    pub time_ms: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PointerAxis {
    pub surface_id: u32,
    pub dx_fixed: i32,
    pub dy_fixed: i32,
    pub time_ms: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyboardKey {
    pub surface_id: u32,
    pub keycode: u32,
    pub pressed: bool,
    pub time_ms: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyboardModifiers {
    pub surface_id: u32,
    pub depressed: u32,
    pub latched: u32,
    pub locked: u32,
    pub group: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionReady {
    pub session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowOpened {
    pub surface_id: u32,
    pub title: String,
    pub app_id: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PopupOpened {
    pub surface_id: u32,
    pub parent_surface_id: u32,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CursorShape {
    pub shape: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowMetadata {
    pub surface_id: u32,
    pub title: Option<String>,
    pub app_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowClosed {
    pub surface_id: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrameUpdate {
    pub surface_id: u32,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub scale: u32,
    pub pixel_format: String,
    pub rect_x: u32,
    pub rect_y: u32,
    pub rect_w: u32,
    pub rect_h: u32,
    pub compression: String,
    #[serde(with = "serde_bytes")]
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetStreamMode {
    /// "auto", "lz4", "h264", or "hevc"
    pub mode: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VideoFrame {
    pub surface_id: u32,
    pub width: u32,
    pub height: u32,
    pub scale: u32,
    pub codec: String,
    pub encoder: String,
    pub pts_ms: u64,
    pub keyframe: bool,
    #[serde(with = "serde_bytes")]
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionExited {
    pub session_id: String,
    pub exit_code: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DataError {
    pub code: String,
    pub message: String,
}

pub fn encode_data_frame(message: &DataMessage) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(message)
}

pub fn decode_data_frame(bytes: &[u8]) -> Result<DataMessage, ProtocolError> {
    decode_cbor_frame(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_frame_update_and_pointer_events() {
        let frame_msg = DataMessage::FrameUpdate(FrameUpdate {
            surface_id: 1,
            width: 320,
            height: 240,
            stride: 320 * 4,
            scale: 2,
            pixel_format: "bgra8".to_string(),
            rect_x: 0,
            rect_y: 0,
            rect_w: 320,
            rect_h: 240,
            compression: "lz4".to_string(),
            payload: vec![1, 2, 3, 4, 5],
        });
        let encoded = encode_data_frame(&frame_msg).expect("encode frame update");
        let decoded = decode_data_frame(&encoded).expect("decode frame update");
        assert_eq!(frame_msg, decoded);

        let motion = DataMessage::PointerMotion(PointerMotion {
            surface_id: 1,
            x_fixed: -512,
            y_fixed: 25600,
            time_ms: 12345,
        });
        let encoded_m = encode_data_frame(&motion).expect("encode motion");
        let decoded_m = decode_data_frame(&encoded_m).expect("decode motion");
        assert_eq!(motion, decoded_m);
    }
}

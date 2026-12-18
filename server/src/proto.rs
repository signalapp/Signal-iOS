//! 와이어 포맷 protobuf 메시지.
//!
//! 원본: signalize-server/websocket-resources/src/main/proto/WebSocketProtocol.proto
//!       signalize-server/service/src/main/proto/TextSecure.proto (Envelope)
//! 필드 번호와 타입은 원본과 1:1로 같아야 한다(클라이언트 호환의 핵심).
//! protoc 없이 빌드되도록 prost derive 로 직접 선언했다.

#[derive(Clone, PartialEq, prost::Message)]
pub struct WebSocketRequestMessage {
    #[prost(string, optional, tag = "1")]
    pub verb: Option<String>,
    #[prost(string, optional, tag = "2")]
    pub path: Option<String>,
    #[prost(bytes = "vec", optional, tag = "3")]
    pub body: Option<Vec<u8>>,
    #[prost(string, repeated, tag = "5")]
    pub headers: Vec<String>,
    #[prost(uint64, optional, tag = "4")]
    pub id: Option<u64>,
}

#[derive(Clone, PartialEq, prost::Message)]
pub struct WebSocketResponseMessage {
    #[prost(uint64, optional, tag = "1")]
    pub id: Option<u64>,
    #[prost(uint32, optional, tag = "2")]
    pub status: Option<u32>,
    #[prost(string, optional, tag = "3")]
    pub message: Option<String>,
    #[prost(string, repeated, tag = "5")]
    pub headers: Vec<String>,
    #[prost(bytes = "vec", optional, tag = "4")]
    pub body: Option<Vec<u8>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, prost::Enumeration)]
#[repr(i32)]
pub enum WebSocketMessageType {
    Unknown = 0,
    Request = 1,
    Response = 2,
}

#[derive(Clone, PartialEq, prost::Message)]
pub struct WebSocketMessage {
    #[prost(enumeration = "WebSocketMessageType", optional, tag = "1")]
    pub r#type: Option<i32>,
    #[prost(message, optional, tag = "2")]
    pub request: Option<WebSocketRequestMessage>,
    #[prost(message, optional, tag = "3")]
    pub response: Option<WebSocketResponseMessage>,
}

/// Envelope.Type. 2, 7 은 원본에서 reserved.
#[derive(Clone, Copy, Debug, PartialEq, Eq, prost::Enumeration)]
#[repr(i32)]
pub enum EnvelopeType {
    Unknown = 0,
    Ciphertext = 1,
    PrekeyBundle = 3,
    ServerDeliveryReceipt = 5,
    UnidentifiedSender = 6,
    PlaintextContent = 8,
}

impl EnvelopeType {
    /// 클라이언트가 보낼 수 있는 타입 (IncomingMessage.isValidEnvelopeType 대응)
    pub fn client_sendable(v: i32) -> Option<Self> {
        match Self::try_from(v).ok()? {
            t @ (Self::Ciphertext
            | Self::PrekeyBundle
            | Self::UnidentifiedSender
            | Self::PlaintextContent) => Some(t),
            Self::Unknown | Self::ServerDeliveryReceipt => None,
        }
    }
}

#[derive(Clone, PartialEq, prost::Message)]
pub struct Envelope {
    #[prost(enumeration = "EnvelopeType", optional, tag = "1")]
    pub r#type: Option<i32>,
    #[prost(uint32, optional, tag = "7")]
    pub source_device: Option<u32>,
    #[prost(uint64, optional, tag = "5")]
    pub client_timestamp: Option<u64>,
    #[prost(bytes = "vec", optional, tag = "8")]
    pub content: Option<Vec<u8>>,
    #[prost(uint64, optional, tag = "10")]
    pub server_timestamp: Option<u64>,
    #[prost(bool, optional, tag = "12")]
    pub ephemeral: Option<bool>,
    #[prost(bool, optional, tag = "14")]
    pub urgent: Option<bool>,
    #[prost(bool, optional, tag = "16")]
    pub story: Option<bool>,
    #[prost(bytes = "vec", optional, tag = "17")]
    pub report_spam_token: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "18")]
    pub shared_mrm_key: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "19")]
    pub source_service_id: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "20")]
    pub destination_service_id: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "21")]
    pub server_guid: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "22")]
    pub updated_pni: Option<Vec<u8>>,
}

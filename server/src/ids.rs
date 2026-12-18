//! ServiceId(ACI/PNI) 문자열/바이너리 변환.
//! 원본: org.whispersystems.textsecuregcm.identity.ServiceIdentifier
//!   문자열: ACI = "<uuid>", PNI = "PNI:<uuid>"
//!   바이너리(compact): ACI = 16바이트 UUID, PNI = 0x01 + 16바이트

use std::fmt;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum IdentityType {
    Aci,
    Pni,
}

impl IdentityType {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Aci => "aci",
            Self::Pni => "pni",
        }
    }
    /// 쿼리 파라미터 `identity=aci|pni` (기본 aci)
    pub fn from_query(v: Option<&str>) -> Option<Self> {
        match v.map(str::to_ascii_lowercase).as_deref() {
            None | Some("aci") => Some(Self::Aci),
            Some("pni") => Some(Self::Pni),
            Some(_) => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ServiceId {
    pub kind: IdentityType,
    pub uuid: Uuid,
}

impl ServiceId {
    pub fn aci(uuid: Uuid) -> Self {
        Self {
            kind: IdentityType::Aci,
            uuid,
        }
    }
    pub fn pni(uuid: Uuid) -> Self {
        Self {
            kind: IdentityType::Pni,
            uuid,
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        if let Some(rest) = s.strip_prefix("PNI:") {
            return Uuid::parse_str(rest).ok().map(Self::pni);
        }
        let s = s.strip_prefix("ACI:").unwrap_or(s);
        Uuid::parse_str(s).ok().map(Self::aci)
    }
    pub fn to_compact_bytes(self) -> Vec<u8> {
        match self.kind {
            IdentityType::Aci => self.uuid.as_bytes().to_vec(),
            IdentityType::Pni => {
                let mut v = Vec::with_capacity(17);
                v.push(0x01);
                v.extend_from_slice(self.uuid.as_bytes());
                v
            }
        }
    }
}

impl fmt::Display for ServiceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.kind {
            IdentityType::Aci => write!(f, "{}", self.uuid),
            IdentityType::Pni => write!(f, "PNI:{}", self.uuid),
        }
    }
}

/// 로그용 축약 (앞 8자리만)
pub fn short(uuid: &Uuid) -> String {
    uuid.simple().to_string()[..8].to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn roundtrip() {
        let u = Uuid::new_v4();
        assert_eq!(ServiceId::parse(&u.to_string()), Some(ServiceId::aci(u)));
        assert_eq!(
            ServiceId::parse(&format!("PNI:{u}")),
            Some(ServiceId::pni(u))
        );
        assert_eq!(ServiceId::pni(u).to_compact_bytes().len(), 17);
        assert_eq!(ServiceId::aci(u).to_compact_bytes().len(), 16);
        assert!(ServiceId::parse("nope").is_none());
    }
}

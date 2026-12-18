//! 난수, 해시, 상수 시간 비교.
//! 비밀번호 저장 방식은 원본 SaltedTokenHash 와 같은 발상: 클라이언트가 만든 고엔트로피 토큰이므로
//! 느린 KDF 대신 솔트 + SHA-256 으로 충분하다. 사람이 고르는 비밀번호가 아니라는 전제(명세 6.2).

use base64::Engine as _;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    getrandom::fill(&mut b).expect("OS random source unavailable");
    b
}

pub fn sha256(parts: &[&[u8]]) -> [u8; 32] {
    let mut h = Sha256::new();
    for p in parts {
        h.update(p);
    }
    h.finalize().into()
}

/// (hash, salt)
pub fn hash_password(password: &str) -> (Vec<u8>, Vec<u8>) {
    let salt = random_bytes::<16>();
    (
        sha256(&[&salt, password.as_bytes()]).to_vec(),
        salt.to_vec(),
    )
}

pub fn verify_password(password: &str, hash: &[u8], salt: &[u8]) -> bool {
    let candidate = sha256(&[salt, password.as_bytes()]);
    candidate.ct_eq(hash).into()
}

pub fn b64() -> base64::engine::GeneralPurpose {
    base64::engine::general_purpose::STANDARD
}

/// 원본은 표준/패딩 생략/URL-safe 를 섞어 받는 곳이 있어 관대하게 해석
pub fn decode_b64(s: &str) -> Option<Vec<u8>> {
    use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
    STANDARD
        .decode(s)
        .or_else(|_| STANDARD_NO_PAD.decode(s))
        .or_else(|_| URL_SAFE.decode(s))
        .or_else(|_| URL_SAFE_NO_PAD.decode(s))
        .ok()
}

/// 사람이 옮겨 적기 쉬운 초대 코드 (Crockford base32 20자 = 100비트)
pub fn new_invite_code() -> String {
    const ALPHA: &[u8] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    let bytes = random_bytes::<20>();
    let s: String = bytes
        .iter()
        .map(|b| ALPHA[(b & 31) as usize] as char)
        .collect();
    format!("{}-{}-{}-{}", &s[0..5], &s[5..10], &s[10..15], &s[15..20])
}

pub fn invite_hash(code: &str) -> Vec<u8> {
    let normalized: String = code
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_uppercase())
        .collect();
    sha256(&[b"signalize-invite-v1", normalized.as_bytes()]).to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn password_roundtrip() {
        let (h, s) = hash_password("token-abc");
        assert!(verify_password("token-abc", &h, &s));
        assert!(!verify_password("token-abd", &h, &s));
    }
    #[test]
    fn invite_normalization() {
        let c = new_invite_code();
        assert_eq!(
            invite_hash(&c),
            invite_hash(&c.to_lowercase().replace('-', " "))
        );
    }
}

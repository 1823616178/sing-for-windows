#[cfg(windows)]
use chengliu_contract::{AppError, ErrorCode, ErrorStage};
#[cfg(windows)]
use windows::Win32::Foundation::{LocalFree, HLOCAL};
#[cfg(windows)]
use windows::Win32::Security::Cryptography::{
    CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
};

#[cfg(windows)]
const DPAPI_ENTROPY: &[u8] = b"Chengliu.Windows10.ProfileSecrets.v1";

#[cfg(windows)]
fn entropy_blob() -> CRYPT_INTEGER_BLOB {
    CRYPT_INTEGER_BLOB {
        cbData: DPAPI_ENTROPY.len() as u32,
        pbData: DPAPI_ENTROPY.as_ptr() as *mut u8,
    }
}

#[cfg(windows)]
fn protect_data(plaintext: &[u8], use_entropy: bool) -> Result<Vec<u8>, AppError> {
    unsafe {
        let input = CRYPT_INTEGER_BLOB {
            cbData: plaintext.len() as u32,
            pbData: plaintext.as_ptr() as *mut u8,
        };
        let entropy = entropy_blob();
        let mut output = CRYPT_INTEGER_BLOB::default();
        CryptProtectData(
            &input,
            None,
            use_entropy.then_some(&entropy),
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        )
        .map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "本机加密保存配置失败，请检查 Windows 当前账户状态",
            )
        })?;

        let slice = std::slice::from_raw_parts(output.pbData, output.cbData as usize);
        let result = slice.to_vec();
        let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(result)
    }
}

#[cfg(windows)]
fn unprotect_data(ciphertext: &[u8], use_entropy: bool) -> Result<Vec<u8>, AppError> {
    unsafe {
        let input = CRYPT_INTEGER_BLOB {
            cbData: ciphertext.len() as u32,
            pbData: ciphertext.as_ptr() as *mut u8,
        };
        let entropy = entropy_blob();
        let mut output = CRYPT_INTEGER_BLOB::default();
        CryptUnprotectData(
            &input,
            None,
            use_entropy.then_some(&entropy),
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        )
        .map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法解密本机保存的配置（可能更换了 Windows 账户），请重新登录或导入",
            )
        })?;

        let slice = std::slice::from_raw_parts(output.pbData, output.cbData as usize);
        let result = slice.to_vec();
        let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(result)
    }
}

/// Encrypt bytes bound to the current Windows user and the application domain.
#[cfg(windows)]
pub fn protect_current_user(plaintext: &[u8]) -> Result<Vec<u8>, AppError> {
    protect_data(plaintext, true)
}

/// Decrypt current and legacy per-user DPAPI payloads.
#[cfg(windows)]
pub fn unprotect_current_user(ciphertext: &[u8]) -> Result<Vec<u8>, AppError> {
    unprotect_data(ciphertext, true).or_else(|_| unprotect_data(ciphertext, false))
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    fn unprotect_without_entropy(ciphertext: &[u8]) -> windows::core::Result<Vec<u8>> {
        unsafe {
            let input = CRYPT_INTEGER_BLOB {
                cbData: ciphertext.len() as u32,
                pbData: ciphertext.as_ptr() as *mut u8,
            };
            let mut output = CRYPT_INTEGER_BLOB::default();
            CryptUnprotectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )?;
            let result = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
            let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
            Ok(result)
        }
    }

    #[test]
    fn new_encryption_uses_domain_entropy() {
        let encrypted = protect_current_user(b"domain-separated").unwrap();
        assert!(unprotect_without_entropy(&encrypted).is_err());
        assert_eq!(
            unprotect_current_user(&encrypted).unwrap(),
            b"domain-separated"
        );
    }

    #[test]
    fn legacy_dpapi_without_entropy_still_decrypts() {
        let encrypted = protect_data(b"legacy-profile", false).unwrap();
        assert_eq!(
            unprotect_current_user(&encrypted).unwrap(),
            b"legacy-profile"
        );
    }

    #[test]
    fn dpapi_round_trip_protects_secrets() {
        let secret = br#"{"uuid":"secret-marker-1234","password":"pw"}"#;
        let encrypted = protect_current_user(secret).unwrap();
        assert_ne!(encrypted.as_slice(), secret.as_slice());
        assert!(!String::from_utf8_lossy(&encrypted).contains("secret-marker-1234"));
        let decrypted = unprotect_current_user(&encrypted).unwrap();
        assert_eq!(decrypted, secret);
    }
}

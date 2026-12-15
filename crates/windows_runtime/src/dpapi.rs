use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use windows::Win32::Foundation::{LocalFree, HLOCAL};
use windows::Win32::Security::Cryptography::{
    CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
};

/// Encrypt bytes bound to the current Windows user via DPAPI (`CryptProtectData`).
pub fn protect_current_user(plaintext: &[u8]) -> Result<Vec<u8>, AppError> {
    unsafe {
        let input = CRYPT_INTEGER_BLOB {
            cbData: plaintext.len() as u32,
            pbData: plaintext.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB::default();
        CryptProtectData(
            &input,
            None,
            None,
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        )
        .map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "使用 Windows DPAPI 加密保护配置失败",
            )
        })?;

        let slice = std::slice::from_raw_parts(output.pbData, output.cbData as usize);
        let result = slice.to_vec();
        let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(result)
    }
}

/// Decrypt bytes previously protected by `protect_current_user`.
pub fn unprotect_current_user(ciphertext: &[u8]) -> Result<Vec<u8>, AppError> {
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
        )
        .map_err(|_| {
            AppError::new(
                ErrorCode::Storage,
                ErrorStage::Storage,
                "无法使用 Windows DPAPI 解密本地配置数据",
            )
        })?;

        let slice = std::slice::from_raw_parts(output.pbData, output.cbData as usize);
        let result = slice.to_vec();
        let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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

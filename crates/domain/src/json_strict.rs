use chengliu_contract::{AppError, ErrorCode, ErrorStage};
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Number, Value};
use std::collections::HashSet;
use std::fmt;

/// Maximum accepted JSON config size (2 MiB).
pub const MAX_CONFIG_BYTES: usize = 2 * 1024 * 1024;

/// Maximum JSON nesting depth (64 levels).
pub const MAX_JSON_DEPTH: usize = 64;

const ERR_DUP_PREFIX: &str = "__CL_DUP_KEY__:";
const ERR_DEPTH_PREFIX: &str = "__CL_MAX_DEPTH__:";

struct StrictJsonSeed {
    depth: usize,
    path: String,
}

impl StrictJsonSeed {
    fn child_key(&self, key: &str) -> String {
        if self.path.is_empty() {
            key.to_string()
        } else {
            format!("{}.{}", self.path, key)
        }
    }

    fn child_index(&self, idx: usize) -> String {
        if self.path.is_empty() {
            format!("[{idx}]")
        } else {
            format!("{}[{idx}]", self.path)
        }
    }
}

impl<'de> DeserializeSeed<'de> for StrictJsonSeed {
    type Value = Value;

    fn deserialize<D>(self, deserializer: D) -> Result<Self::Value, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        if self.depth > MAX_JSON_DEPTH {
            return Err(de::Error::custom(format!(
                "{ERR_DEPTH_PREFIX}{}",
                self.path
            )));
        }
        deserializer.deserialize_any(StrictJsonVisitor { seed: self })
    }
}

struct StrictJsonVisitor {
    seed: StrictJsonSeed,
}

impl<'de> Visitor<'de> for StrictJsonVisitor {
    type Value = Value;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any valid JSON value")
    }

    fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
        Ok(Value::Bool(v))
    }

    fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
        Ok(Value::Number(v.into()))
    }

    fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
        Ok(Value::Number(v.into()))
    }

    fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E>
    where
        E: de::Error,
    {
        Number::from_f64(v)
            .map(Value::Number)
            .ok_or_else(|| de::Error::custom("invalid non-finite float"))
    }

    fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
        Ok(Value::String(v.to_string()))
    }

    fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
        Ok(Value::String(v))
    }

    fn visit_none<E>(self) -> Result<Self::Value, E> {
        Ok(Value::Null)
    }

    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(Value::Null)
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
    where
        A: SeqAccess<'de>,
    {
        let next_depth = self.seed.depth + 1;
        if next_depth > MAX_JSON_DEPTH {
            return Err(de::Error::custom(format!(
                "{ERR_DEPTH_PREFIX}{}",
                self.seed.path
            )));
        }
        let mut vec = Vec::new();
        let mut idx = 0usize;
        while let Some(elem) = seq.next_element_seed(StrictJsonSeed {
            depth: next_depth,
            path: self.seed.child_index(idx),
        })? {
            vec.push(elem);
            idx += 1;
        }
        Ok(Value::Array(vec))
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: MapAccess<'de>,
    {
        let next_depth = self.seed.depth + 1;
        if next_depth > MAX_JSON_DEPTH {
            return Err(de::Error::custom(format!(
                "{ERR_DEPTH_PREFIX}{}",
                self.seed.path
            )));
        }
        let mut out = Map::new();
        let mut seen = HashSet::new();
        while let Some(key) = map.next_key::<String>()? {
            let child_path = self.seed.child_key(&key);
            if !seen.insert(key.clone()) {
                return Err(de::Error::custom(format!("{ERR_DUP_PREFIX}{child_path}")));
            }
            let val = map.next_value_seed(StrictJsonSeed {
                depth: next_depth,
                path: child_path,
            })?;
            out.insert(key, val);
        }
        Ok(Value::Object(out))
    }
}

/// Strictly parse UTF-8 JSON object bytes, enforcing size, HTML-page rejection,
/// nesting depth <= 64, no duplicate object keys at any level, and no trailing tokens.
pub fn parse_strict_json_object(bytes: &[u8]) -> Result<Map<String, Value>, AppError> {
    if bytes.is_empty() {
        return Err(AppError::new(
            ErrorCode::JsonInvalid,
            ErrorStage::Parse,
            "配置内容为空",
        ));
    }
    if bytes.len() > MAX_CONFIG_BYTES {
        return Err(AppError::new(
            ErrorCode::InputTooLarge,
            ErrorStage::Parse,
            "配置文件超过 2 MiB 上限",
        ));
    }

    let text = std::str::from_utf8(bytes).map_err(|_| {
        AppError::new(
            ErrorCode::InputNotUtf8,
            ErrorStage::Parse,
            "配置文件不是有效的 UTF-8 文本",
        )
    })?;

    // Strip optional UTF-8 BOM.
    let trimmed = text.trim_start_matches('\u{feff}').trim();
    if trimmed.is_empty() {
        return Err(AppError::new(
            ErrorCode::JsonInvalid,
            ErrorStage::Parse,
            "配置内容为空",
        ));
    }

    let lower_prefix: String = trimmed.chars().take(64).collect::<String>().to_ascii_lowercase();
    if lower_prefix.starts_with("<!doctype")
        || lower_prefix.starts_with("<html")
        || lower_prefix.starts_with("<head")
        || lower_prefix.starts_with("<body")
        || lower_prefix.starts_with("<?xml")
        || trimmed.starts_with('<')
    {
        return Err(AppError::new(
            ErrorCode::InputHtmlResponse,
            ErrorStage::Parse,
            "收到的内容看起来是网页或登录页，而非 sing-box JSON 配置",
        ));
    }

    let mut de = serde_json::Deserializer::from_str(trimmed);
    // serde_json default recursion limit is 128, well above MAX_JSON_DEPTH (64),
    // so our StrictJsonSeed depth check triggers first with exact JSON path.

    let value = StrictJsonSeed {
        depth: 0,
        path: String::new(),
    }
    .deserialize(&mut de)
    .map_err(map_serde_err)?;

    de.end().map_err(|_| {
        AppError::new(
            ErrorCode::JsonInvalid,
            ErrorStage::Parse,
            "JSON 末尾包含多余的非预期内容",
        )
    })?;

    match value {
        Value::Object(map) => Ok(map),
        _ => Err(AppError::new(
            ErrorCode::JsonInvalid,
            ErrorStage::Parse,
            "sing-box 配置根节点必须是 JSON 对象",
        )),
    }
}

fn map_serde_err(err: serde_json::Error) -> AppError {
    let msg = err.to_string();
    if let Some(idx) = msg.find(ERR_DUP_PREFIX) {
        let rest = &msg[idx + ERR_DUP_PREFIX.len()..];
        let path = rest
            .split(" at line ")
            .next()
            .unwrap_or(rest)
            .trim()
            .to_string();
        return AppError::new(
            ErrorCode::JsonDuplicateKey,
            ErrorStage::Parse,
            format!("配置包含重复字段，已拒绝解析（{path}）"),
        )
        .with_field(path);
    }
    if let Some(idx) = msg.find(ERR_DEPTH_PREFIX) {
        let rest = &msg[idx + ERR_DEPTH_PREFIX.len()..];
        let path = rest
            .split(" at line ")
            .next()
            .unwrap_or(rest)
            .trim()
            .to_string();
        return AppError::new(
            ErrorCode::JsonTooDeep,
            ErrorStage::Parse,
            "配置 JSON 嵌套超过 64 层上限",
        )
        .with_field(path);
    }
    AppError::new(
        ErrorCode::JsonInvalid,
        ErrorStage::Parse,
        format!(
            "JSON 语法无效（第 {} 行，第 {} 列）",
            err.line(),
            err.column()
        ),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_duplicate_keys_with_exact_path() {
        let json = br#"{"outbounds":[{"tag":"a","type":"direct","tag":"b"}]}"#;
        let err = parse_strict_json_object(json).unwrap_err();
        assert_eq!(err.code, ErrorCode::JsonDuplicateKey);
        assert_eq!(err.field_path.as_deref(), Some("outbounds[0].tag"));
    }

    #[test]
    fn rejects_html_login_page() {
        let html = b"<!DOCTYPE html><html><body>Login required</body></html>";
        let err = parse_strict_json_object(html).unwrap_err();
        assert_eq!(err.code, ErrorCode::InputHtmlResponse);
    }

    #[test]
    fn rejects_excessive_nesting_depth() {
        let mut s = String::new();
        for _ in 0..70 {
            s.push_str("{\"a\":");
        }
        s.push('1');
        for _ in 0..70 {
            s.push('}');
        }
        let err = parse_strict_json_object(s.as_bytes()).unwrap_err();
        assert_eq!(err.code, ErrorCode::JsonTooDeep);
    }

    #[test]
    fn rejects_oversized_input() {
        let big = vec![b' '; MAX_CONFIG_BYTES + 1];
        let err = parse_strict_json_object(&big).unwrap_err();
        assert_eq!(err.code, ErrorCode::InputTooLarge);
    }
}

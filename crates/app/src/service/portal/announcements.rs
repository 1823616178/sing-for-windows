use super::*;
use serde_json::json;
use std::time::Duration;

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct AnnouncementItem {
    pub id: String,
    pub title: String,
    pub content: String,
    #[serde(default = "default_level")]
    pub level: String,
    #[serde(default = "default_audience")]
    pub audience: String,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub popup: bool,
    #[serde(default)]
    pub starts_ts: Option<i64>,
    #[serde(default)]
    pub ends_ts: Option<i64>,
    #[serde(default)]
    pub created_ts: i64,
    #[serde(default)]
    pub updated_ts: i64,
    #[serde(default)]
    pub read: bool,
    #[serde(default)]
    pub read_ts: Option<i64>,
}

fn default_level() -> String {
    "info".to_owned()
}

fn default_audience() -> String {
    "all".to_owned()
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct AnnouncementList {
    #[serde(default)]
    pub items: Vec<AnnouncementItem>,
    #[serde(default)]
    pub unread_count: usize,
    #[serde(default = "default_true")]
    pub supported: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct MarkAnnouncementsReadResult {
    pub ok: bool,
    #[serde(default)]
    pub unread_count: usize,
}

#[derive(Deserialize)]
struct RawAnnouncementList {
    #[serde(default)]
    items: Vec<AnnouncementItem>,
    #[serde(default)]
    unread_count: Option<usize>,
}

fn sanitize_item(mut item: AnnouncementItem, is_public: bool) -> Option<AnnouncementItem> {
    item.id = item.id.trim().to_owned();
    item.title = item.title.trim().to_owned();
    item.content = item.content.trim().to_owned();
    if item.id.is_empty()
        || item.id.len() > 64
        || item.title.is_empty()
        || item.title.chars().count() > 200
        || item.content.is_empty()
        || item.content.chars().count() > 8000
    {
        return None;
    }
    if !matches!(item.level.as_str(), "info" | "maintenance" | "urgent") {
        item.level = "info".to_owned();
    }
    if is_public {
        item.audience = "public".to_owned();
        item.read = false;
        item.read_ts = None;
    } else if !matches!(item.audience.as_str(), "public" | "all" | "groups") {
        item.audience = "all".to_owned();
    }
    Some(item)
}

fn valid_ann_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

impl AppService {
    pub async fn portal_public_announcements(
        &self,
        base: &str,
    ) -> Result<AnnouncementList, AppError> {
        let portal = Portal::new(base)?;
        let response = portal
            .client
            .get(portal.endpoint("announcements/public"))
            .header("Accept", "application/json")
            .header("Cache-Control", "no-store")
            .timeout(Duration::from_secs(5))
            .send()
            .await
            .map_err(network)?;
        if matches!(
            response.status(),
            StatusCode::NOT_FOUND | StatusCode::FORBIDDEN
        ) {
            return Ok(AnnouncementList {
                items: Vec::new(),
                unread_count: 0,
                supported: false,
            });
        }
        let bytes = read_response(response, false).await?;
        let raw: RawAnnouncementList =
            serde_json::from_slice(&bytes).map_err(|_| invalid_response())?;
        let items: Vec<AnnouncementItem> = raw
            .items
            .into_iter()
            .take(50)
            .filter_map(|item| sanitize_item(item, true))
            .collect();
        Ok(AnnouncementList {
            items,
            unread_count: 0,
            supported: true,
        })
    }

    pub async fn portal_announcements(&self, id: &str) -> Result<AnnouncementList, AppError> {
        let (portal, session, _) = self.portal_context(id).await?;
        let response = portal
            .client
            .get(portal.endpoint("announcements"))
            .bearer_auth(&session.access_token)
            .header("Accept", "application/json")
            .send()
            .await
            .map_err(network)?;
        if response.status() == StatusCode::NOT_FOUND {
            return Ok(AnnouncementList {
                items: Vec::new(),
                unread_count: 0,
                supported: false,
            });
        }
        let bytes = portal.read(&session, response).await?;
        let raw: RawAnnouncementList =
            serde_json::from_slice(&bytes).map_err(|_| invalid_response())?;
        let items: Vec<AnnouncementItem> = raw
            .items
            .into_iter()
            .take(50)
            .filter_map(|item| sanitize_item(item, false))
            .collect();
        let computed_unread = items.iter().filter(|item| !item.read).count();
        let unread_count = raw.unread_count.unwrap_or(computed_unread);
        Ok(AnnouncementList {
            items,
            unread_count,
            supported: true,
        })
    }

    pub async fn portal_mark_announcements_read(
        &self,
        id: &str,
        ids: Vec<String>,
        all: bool,
    ) -> Result<MarkAnnouncementsReadResult, AppError> {
        if all && !ids.is_empty() {
            return Err(error("请勿同时指定全部已读和单条公告编号"));
        }
        if !all && (ids.is_empty() || ids.len() > 100 || !ids.iter().all(|s| valid_ann_id(s))) {
            return Err(error("公告编号格式无效"));
        }
        let (portal, session, _) = self.portal_context(id).await?;
        let body = if all {
            json!({ "all": true })
        } else {
            json!({ "ids": ids })
        };
        let response = portal
            .client
            .post(portal.endpoint("announcements/read"))
            .bearer_auth(&session.access_token)
            .header("Accept", "application/json")
            .json(&body)
            .send()
            .await
            .map_err(network)?;
        let bytes = portal.read(&session, response).await?;
        let result: MarkAnnouncementsReadResult =
            serde_json::from_slice(&bytes).map_err(|_| invalid_response())?;
        if !result.ok {
            return Err(invalid_response());
        }
        Ok(result)
    }
}

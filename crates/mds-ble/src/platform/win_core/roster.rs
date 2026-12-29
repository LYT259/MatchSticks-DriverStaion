//! Peripheral 角色的每设备身份与订阅簿记（纯逻辑）。
//!
//! 身份认不出的客户端（空 key）按 fail-closed 拒绝：两个未知客户端绝不能折叠成同一个
//! `peer_id` 而收到彼此的单播通知。

use std::collections::{HashMap, HashSet};

#[derive(Default)]
pub(crate) struct ClientRoster {
    pub(crate) key_to_id: HashMap<String, u64>,
    id_to_key: HashMap<u64, String>,
    pub(crate) subscribed_ids: HashSet<u64>,
    closed_keys: HashSet<String>,
}

impl ClientRoster {
    fn id_for_key(&mut self, key: &str, next_id: &mut u64) -> Option<u64> {
        if key.is_empty() {
            return None;
        }
        if let Some(id) = self.key_to_id.get(key) {
            return Some(*id);
        }
        let id = (*next_id).max(10);
        *next_id = id.saturating_add(1);
        self.key_to_id.insert(key.to_owned(), id);
        self.id_to_key.insert(id, key.to_owned());
        Some(id)
    }

    /// 按当前在场的客户端对账，返回 `(新连上的, 已离开的)`，各自按 id 升序。
    pub(crate) fn reconcile_subscriptions(
        &mut self,
        present_keys: &[String],
        next_id: &mut u64,
    ) -> (Vec<u64>, Vec<u64>) {
        let present_set: HashSet<&str> = present_keys.iter().map(|s| s.as_str()).collect();
        let mut sorted_keys: Vec<&str> = present_set.iter().copied().collect();
        sorted_keys.sort_unstable();
        let mut current_ids: HashSet<u64> = HashSet::new();
        for key in sorted_keys {
            if let Some(pid) = self.id_for_key(key, next_id) {
                if !self.closed_keys.contains(key) {
                    current_ids.insert(pid);
                }
            }
        }

        let mut removed: Vec<u64> = self.subscribed_ids.difference(&current_ids).copied().collect();
        removed.sort_unstable();
        for pid in &removed {
            self.subscribed_ids.remove(pid);
        }
        // 本地关掉的客户端真正退订 / 断开之后，清掉它的 closed 闩，
        // 之后一次真实的重新订阅可以建立一条新连接。
        self.closed_keys.retain(|k| present_set.contains(k.as_str()));

        let mut added: Vec<u64> = current_ids.difference(&self.subscribed_ids).copied().collect();
        added.sort_unstable();
        for pid in &added {
            self.subscribed_ids.insert(*pid);
        }
        (added, removed)
    }

    /// 本地软件撤销：摘掉它、闩住它的 key，直到它真正退订为止。
    pub(crate) fn close_local(&mut self, peer_id: u64) -> bool {
        let was_active = self.subscribed_ids.remove(&peer_id);
        if let Some(key) = self.id_to_key.get(&peer_id) {
            self.closed_keys.insert(key.clone());
        }
        was_active
    }

    pub(crate) fn allows_inbound_from(&mut self, key: &str, next_id: &mut u64) -> Option<u64> {
        if key.is_empty() || self.closed_keys.contains(key) {
            return None;
        }
        self.id_for_key(key, next_id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_roster_preserves_strict_identity_and_unicast_membership() {
        let mut roster = ClientRoster::default();
        let mut next_id = 10u64;

        // Empty/unknown identity keys never allocate or collapse into a default peer id.
        assert_eq!(roster.id_for_key("", &mut next_id), None);
        assert_eq!(roster.allows_inbound_from("", &mut next_id), None);

        let a = roster.id_for_key("device-A", &mut next_id).unwrap();
        let b = roster.id_for_key("device-B", &mut next_id).unwrap();
        assert_ne!(a, b);
        assert_eq!(roster.id_for_key("device-A", &mut next_id), Some(a));

        let (added, removed) = roster.reconcile_subscriptions(
            &["device-B".to_owned(), "device-A".to_owned(), "device-A".to_owned()],
            &mut next_id,
        );
        assert_eq!(added, vec![a, b]);
        assert!(removed.is_empty());

        // Member B leaves: only B is removed, A remains untouched.
        let (added2, removed2) =
            roster.reconcile_subscriptions(&["device-A".to_owned()], &mut next_id);
        assert!(added2.is_empty());
        assert_eq!(removed2, vec![b]);
        assert!(roster.subscribed_ids.contains(&a));
        assert!(!roster.subscribed_ids.contains(&b));

        // Local close on A suppresses inbound fragments and prevents auto re-add until real unsubscribe.
        assert!(roster.close_local(a));
        assert_eq!(roster.allows_inbound_from("device-A", &mut next_id), None);
        let (added3, removed3) =
            roster.reconcile_subscriptions(&["device-A".to_owned()], &mut next_id);
        assert!(added3.is_empty() && removed3.is_empty());
        assert!(!roster.subscribed_ids.contains(&a));

        // Genuine unsubscribe clears latch; subsequent re-subscribe reuses the same stable peer id.
        let _ = roster.reconcile_subscriptions(&[], &mut next_id);
        assert_eq!(roster.allows_inbound_from("device-A", &mut next_id), Some(a));
        let (added4, _) =
            roster.reconcile_subscriptions(&["device-A".to_owned()], &mut next_id);
        assert_eq!(added4, vec![a]);
    }
}

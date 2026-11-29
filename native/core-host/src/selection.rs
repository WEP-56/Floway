//! A selection transaction may reorder selector members, and nothing else.
//! Validate the complete immutable snapshot before touching live groups so
//! rollback/restart continues to describe exactly the selected configuration.
use serde_json::Value;

pub fn plan(previous: &str, candidate: &str) -> Result<Vec<(String, String)>, String> {
    let mut old: Value = serde_json::from_str(previous).map_err(|_| "Invalid current config")?;
    let mut new: Value = serde_json::from_str(candidate).map_err(|_| "Invalid selection config")?;
    let mut selections = Vec::new();
    for (config, capture) in [(&mut old, false), (&mut new, true)] {
        let groups = config["proxy-groups"]
            .as_array_mut()
            .ok_or("Missing groups")?;
        for group in groups {
            if group["type"] != "select" {
                continue;
            }
            let name = group["name"].as_str().ok_or("Invalid group")?.to_owned();
            let members = group["proxies"].as_array_mut().ok_or("Invalid members")?;
            if capture {
                selections.push((
                    name,
                    members
                        .first()
                        .and_then(Value::as_str)
                        .ok_or("Empty selector")?
                        .to_owned(),
                ));
            }
            members.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
        }
    }
    if old != new {
        return Err("快速切换只能修改手动策略组的选择，配置内容已改变".into());
    }
    Ok(selections)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn accepts_selector_permutations_but_rejects_other_changes() {
        let old = json!({"rules":["MATCH,PROXY"], "dns":{"enable":false},
            "proxy-groups":[{"name":"PROXY","type":"select","proxies":["a","b"]},
            {"name":"AUTO","type":"fallback","proxies":["a","b"]}]});
        let mut new = old.clone();
        new["proxy-groups"][0]["proxies"] = json!(["b", "a"]);
        assert_eq!(
            plan(&old.to_string(), &new.to_string()).unwrap(),
            vec![("PROXY".into(), "b".into())]
        );
        for changed in [
            {
                let mut v = new.clone();
                v["dns"]["enable"] = json!(true);
                v
            },
            {
                let mut v = new.clone();
                v["rules"] = json!(["MATCH,DIRECT"]);
                v
            },
            {
                let mut v = new.clone();
                v["proxy-groups"][1]["proxies"] = json!(["b", "a"]);
                v
            },
            {
                let mut v = new.clone();
                v["proxy-groups"][0]["proxies"] = json!(["b", "c"]);
                v
            },
        ] {
            assert!(plan(&old.to_string(), &changed.to_string()).is_err());
        }
    }
}

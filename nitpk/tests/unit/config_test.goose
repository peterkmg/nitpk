// Configuration publication, normalized bindings and ordered placement.
namespace config_test;

import goosetest;
import libnit;
import src.config.read;

fn test_binding_overlay_and_explicit_unbind(t: goosetest::Test&) {
  var settings = config::Settings {};
  let tab, ok = config::parse_chord("Super+Tab");
  t.assert_true(ok);
  t.assert_true(settings.resolve(tab) == config::Action.FocusNext);

  let key, valid = config::parse_chord("CTRL+Alt+F4");
  let reordered, match_ok = config::parse_chord("alt+ctrl+f4");
  t.assert_true(valid && match_ok);
  settings.bindings.push(config::Binding { chord: key, action: config::Action.Close });
  t.assert_true(settings.resolve(reordered) == config::Action.Close);
  t.assert_true(settings.resolve(tab) == config::Action.FocusNext);

  settings.bindings.push(config::Binding { chord: tab, action: config::Action.Unbind });
  t.assert_true(settings.resolve(tab) == config::Action.Unbind);
  let _, duplicate = config::parse_chord("Alt+ALT+Tab");
  t.assert_false(duplicate);
}

fn test_invalid_reload_supersedes_old_success(t: goosetest::Test&) {
  var live = config::Active { latest: 1, .. };
  var candidate = config::Candidate { sequence: 1, .. };
  candidate.settings.border_width = 8;
  t.assert_true(live.publish(candidate));

  live.latest = 3;
  candidate.sequence = 3;
  candidate.settings.border_width = 12;
  candidate.error.append("broken include");
  t.assert_false(live.publish(candidate));

  candidate.error.clear();
  candidate.sequence = 2;
  t.assert_false(live.publish(candidate));
  t.assert_eq(1, live.generation);
  t.assert_eq(8, live.settings.border_width);
}

fn test_map_rule_last_match(t: goosetest::Test&) {
  var settings = config::Settings {};
  var rule = config::Rule {};
  rule.app_id.append("org.example.Editor");
  settings.rules.push(rule);
  rule.placement = config::Placement.Center;
  settings.rules.push(rule);

  let placement, matched = settings.placement("org.example.Editor");
  t.assert_true(matched && placement == config::Placement.Center);
  let _, other = settings.placement("unrelated");
  t.assert_false(other);
}

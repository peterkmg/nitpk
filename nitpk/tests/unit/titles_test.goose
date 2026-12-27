// Shell title rasterization stays independent of the Vulkan backend.
namespace titles_test;

import goosetest;
import src.config.model;
import src.titles.cache;

fn test_title_limits_and_icon_scaling(t: goosetest::Test&) {
  var job = titles::Job {};
  var pixels: u8[>..] = [];
  var clipped = false;
  t.assert_false(titles::rasterize(job, pixels, clipped));

  job.key.width = titles::MAX_WIDTH + 1;
  t.assert_false(titles::rasterize(job, pixels, clipped));
  job.key.width = 120;
  job.key.scale = 180;
  for i in config::ICON_BYTES / 4 { job.icon.bytes.append([0, 0, 127, 127]); }
  t.assert_true(titles::rasterize(job, pixels, clipped));
  t.assert_eq(120 * 36 * 4, pixels.len);
  let start = (6 * 120 + 12) * 4;
  t.assert_eq(0, pixels[start - 1]);
  t.assert_eq(127, pixels[start + 2]);
  t.assert_eq(127, pixels[start + 3]);

  job.key.text.append("A long title with different scripts مرحبا 日本語 🪿");
  t.assert_true(titles::rasterize(job, pixels, clipped));
  t.assert_true(clipped);
}

fn test_icon_revision_tracks_only_published_pixels(t: goosetest::Test&) {
  var active = config::Active { latest: 1, .. };
  var candidate = config::Candidate { sequence: 1, .. };
  candidate.settings.icon.bytes.push(10);
  t.assert_true(active.publish(candidate));
  t.assert_eq(1, active.icon_revision);

  candidate.sequence = 2;
  active.latest = 2;
  t.assert_true(active.publish(candidate));
  t.assert_eq(1, active.icon_revision);

  candidate.sequence = 3;
  active.latest = 3;
  candidate.settings.icon.bytes.clear();
  candidate.error.append("bad icon");
  t.assert_false(active.publish(candidate));
  t.assert_eq(1, active.icon_revision);
  t.assert_eq(10, active.settings.icon.bytes[0]);

  candidate.error.clear();
  t.assert_true(active.publish(candidate));
  t.assert_eq(2, active.icon_revision);
}

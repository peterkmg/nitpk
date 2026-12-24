// Platform OS module aggregator (expects the caller or `src/platform/os.goose` to import `native.linux`).
namespace platform;

import .fd;
import .fs;
import .poll;
import .shm;
import .socket;

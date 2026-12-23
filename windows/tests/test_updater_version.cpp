#include "updater/Updater.h"
#include <cstdio>

using namespace tv::updater;

#define CHECK(expr) do { if (!(expr)) { std::fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #expr); return 1; } } while (0)

int main() {
    // A pre-release build has to know it is one, or it never moves on to the release.
    CHECK(currentVersion() == EXPECTED_VERSION);
    CHECK(isNewerVersion("3.2.4", "3.2.4-beta.1"));
    CHECK(isNewerVersion("3.2.4-beta.2", "3.2.4-beta.1"));
    CHECK(!isNewerVersion("3.2.4-beta.1", "3.2.4"));
    CHECK(!isNewerVersion("3.2.3", "3.2.4-beta.1"));
    std::puts("test_updater_version OK");
    return 0;
}

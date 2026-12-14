// Uses the official structs and production chord function. No service is started.
#include "../../Support/UniversalControl/KeyboardClient.cpp"
#include <cassert>
#include <iostream>
#include <type_traits>

int main() {
    unsigned tested = 0;
    for (uint16_t usage = 4; usage <= 0x91; ++usage) {
        for (uint8_t flags = 0; flags < 32; ++flags) {
            bool fn = flags & 16;
            int keys = 0, functions = 0;
            chord(usage, flags & 15, fn, [&](const auto& r) {
                if constexpr (std::is_same_v<std::decay_t<decltype(r)>, report::keyboard_input>) {
                    assert(functions == int(fn));
                    if (keys++ == 0) {
                        assert(r.modifiers.get_raw_value() == (flags & 15));
                        assert(r.keys.exists(usage));
                    } else {
                        assert(r.modifiers.empty() && r.keys.empty());
                    }
                } else {
                    assert(fn);
                    if (functions++ == 0) {
                        assert(keys == 0 && r.keys.exists(3));
                    } else {
                        assert(keys == 2 && r.keys.empty());
                    }
                }
            }, [](auto) {});
            assert(keys == 2 && functions == (fn ? 2 : 0));
            ++tested;
        }
    }
    assert(tested == 4544 && !keyboardReady());
    std::cout << tested << " in-memory press/release sequences verified; driver not started\n";
}

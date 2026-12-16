// Uses the official structs and production chord function. No service is started.
#include "../../Support/UniversalControl/KeyboardClient.cpp"
#include <cassert>
#include <iostream>
#include <type_traits>

int main() {
    FocusPointer pointerState;
    const auto now = FocusPointer::Clock::now();
    DriverReadiness keyboardState;
    assert(!keyboardState.needsRetry(now));
    keyboardState.initializing(now);
    assert(!keyboardState.needsRetry(now + 1999ms));
    assert(keyboardState.needsRetry(now + 2s));
    assert(!keyboardState.needsRetry(now + 3s));
    keyboardState.ready = true;
    assert(!keyboardState.needsRetry(now + 60s));
    keyboardState.ready = false;
    assert(keyboardState.needsRetry(now + 61s));
    assert(!keyboardState.needsRetry(now + 62s));
    keyboardState.closed();
    assert(!keyboardState.needsRetry(now + 90s));
    keyboardState.initializing(now + 91s);
    assert(!keyboardState.needsRetry(now + 92s));
    assert(keyboardState.needsRetry(now + 93s));
    std::cout << "Verified keyboard initialization after loss of readiness without a disconnect\n";
    assert(!pointerState.needsUpdate(false, now));
    assert(pointerState.needsUpdate(true, now));
    assert(!pointerState.needsUpdate(true, now + 1900ms));
    assert(pointerState.needsUpdate(true, now + 2s));
    pointerState.ready = true;
    assert(!pointerState.needsUpdate(true, now + 60s));
    assert(pointerState.needsUpdate(false, now + 61s));
    assert(!pointerState.ready && !pointerState.enabled);
    assert(pointerState.needsUpdate(true, now + 61s));
    pointerState.closed();
    assert(!pointerState.needsUpdate(true, now + 88s));
    pointerState.initializing(now + 90s);
    assert(!pointerState.needsUpdate(true, now + 91s));
    assert(pointerState.needsUpdate(true, now + 92s));
    std::cout << "Verified bounded pointer initialization retry without input\n";
    unsigned edges = 0;
    focusPulse([&](const report::pointing_input& input) {
        assert(input.x == 0 && input.y == 0);
        assert(input.vertical_wheel == 0 && input.horizontal_wheel == 0);
        assert(input.buttons.get_raw_value() == (edges == 0 ? 0x80u : 0u));
        ++edges;
    }, [&](auto delay) { assert(edges == 1 && delay == 12ms); });
    assert(edges == 2 && !focusPointerReady() && !requestKeyboardFocus());
    std::cout << "Verified button 8 down and release with zero motion and no wheel reports\n";
    unsigned tested = 0;
    for (uint16_t usage = 4; usage <= 0x91; ++usage) {
        for (uint8_t flags = 0; flags < 32; ++flags) {
            bool fn = flags & 16;
            int keys = 0, functions = 0;
            int checks = 0;
            const bool sent = chord(usage, flags & 15, fn, [&](const auto& r) {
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
            }, [](auto) {}, [&] { ++checks; return true; });
            assert(sent && checks == int(fn));
            assert(keys == 2 && functions == (fn ? 2 : 0));
            ++tested;
        }
    }
    assert(tested == 4544 && !keyboardReady());
    std::cout << tested << " in-memory press/release sequences verified; driver not started\n";
    unsigned functionEdges = 0;
    auto age = 498ms;
    const bool sent = chord(0x1a, 8, true, [&](const auto& r) {
        if constexpr (std::is_same_v<std::decay_t<decltype(r)>, report::apple_vendor_top_case_input>) {
            assert(r.keys.empty() == (functionEdges == 1));
            ++functionEdges;
        } else {
            assert(false && "Main key posted after Fn cancellation");
        }
    }, [&](auto delay) { age += delay; }, [&] { return age < 500ms; });
    assert(!sent && functionEdges == 2 && age == 506ms);
    std::cout << "Expired Fn prefix released without a main key\n";
}

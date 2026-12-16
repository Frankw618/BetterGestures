#include "KeyboardClient.h"
#include <CoreGraphics/CoreGraphics.h>
#include <atomic>
#include <chrono>
#include <memory>
#include <thread>
#include <pqrs/karabiner/driverkit/virtual_hid_device_driver.hpp>
#include <pqrs/karabiner/driverkit/virtual_hid_device_service.hpp>
#include <pqrs/osx/autorelease_pool.hpp>

namespace service = pqrs::karabiner::driverkit::virtual_hid_device_service;
namespace report = pqrs::karabiner::driverkit::virtual_hid_device_driver::hid_report;
using namespace std::chrono_literals;

namespace {
// All commands run on the helper's serial queue. The driver signals readiness
// on its own thread. A reconnect must never replay a previous gesture.
std::unique_ptr<service::client> device;

// A driver reset can revoke readiness without closing the service socket.
// Connection callbacks and the serial report queue share the next retry time.
struct KeyboardState {
    using Clock = std::chrono::steady_clock;
    std::atomic<bool> ready{false};
    std::atomic<Clock::time_point> retryAfter{Clock::time_point::max()};

    void connected(Clock::time_point now) {
        ready = false;
        retryAfter = now + 2s;
    }
    void closed() {
        retryAfter = Clock::time_point::max();
        ready = false;
    }
    bool needsRetry(Clock::time_point now) {
        auto deadline = retryAfter.load();
        return !ready && now >= deadline && retryAfter.compare_exchange_strong(deadline, now + 2s);
    }
};
KeyboardState keyboard;

void initializeKeyboard(service::client& client) {
    service::virtual_hid_keyboard_parameters params;
    params.set_country_code(pqrs::hid::country_code::us);
    client.async_virtual_hid_keyboard_initialize(params, true);
}

struct FocusPointer {
    using Clock = std::chrono::steady_clock;
    std::atomic<bool> enabled{false};
    std::atomic<bool> ready{false};
    // Only the serial report queue updates this deadline. A lost readiness
    // report can be retried on demand without creating a timer or replaying input.
    Clock::time_point retryAfter{};

    bool needsUpdate(bool requested, Clock::time_point now) {
        const bool changed = enabled.exchange(requested) != requested;
        if (!changed && (!requested || ready || now < retryAfter)) return false;
        ready = false;
        retryAfter = now + 2s;
        return true;
    }
};
FocusPointer pointer;

// Button 8 is the highest of 32, 16 and 8 that transferred keyboard focus
// in our Universal Control trials. Never substitute a different button.
template <class Submit, class Delay>
void focusPulse(Submit submit, Delay delay) {
    report::pointing_input down;
    down.buttons.insert(8);
    submit(down);
    delay(12ms);
    submit(report::pointing_input{});
}

template <class Submit, class Delay, class Validate>
bool chord(uint16_t usage, uint8_t modifiers, bool function, Submit submit, Delay delay, Validate afterFn) {
    if (function) {
        report::apple_vendor_top_case_input fn;
        fn.keys.insert(type_safe::get(pqrs::hid::usage::apple_vendor_top_case::keyboard_fn));
        submit(fn);
        delay(8ms);
        // A cancellation during the Fn lead-in still needs a balanced Fn up.
        if (!afterFn()) {
            submit(report::apple_vendor_top_case_input{});
            return false;
        }
    }
    report::keyboard_input down;
    for (auto bit : { report::modifier::left_command, report::modifier::left_shift,
                      report::modifier::left_control, report::modifier::left_option }) {
        if (modifiers & static_cast<uint8_t>(bit)) down.modifiers.insert(bit);
    }
    down.keys.insert(usage);
    submit(down);
    delay(15ms);
    submit(report::keyboard_input{});
    if (function) {
        delay(8ms);
        submit(report::apple_vendor_top_case_input{});
    }
    return true;
}
}

bool keyboardStart() {
    try {
        if (device) {
            if (keyboard.needsRetry(KeyboardState::Clock::now())) initializeKeyboard(*device);
            return true;
        }
        pqrs::dispatcher::extra::initialize_shared_dispatcher(
            pqrs::osx::autorelease_pool::execute_with_autorelease_pool);
        auto client = std::make_unique<service::client>();
        // The library reconnects the socket itself. Initialize this client's
        // keyboard on every new connection, including after a daemon restart.
        client->connected.connect([sender = client.get()] {
            keyboard.connected(KeyboardState::Clock::now());
            pointer.ready = false;
            initializeKeyboard(*sender);
            if (pointer.enabled) sender->async_virtual_hid_pointing_initialize();
        });
        client->closed.connect([] { keyboard.closed(); pointer.ready = false; });
        client->virtual_hid_keyboard_ready.connect([](bool value) { keyboard.ready = value; });
        client->virtual_hid_pointing_ready.connect([](bool value) { pointer.ready = value && pointer.enabled; });
        client->async_start();
        device = std::move(client);
        return true;
    } catch (...) {
        keyboard.ready = false;
        return false;
    }
}

bool keyboardReady() { return keyboard.ready.load(); }

void enableFocusPointer(bool enabled) {
    if (!pointer.needsUpdate(enabled, FocusPointer::Clock::now()) || !device) return;
    try {
        if (enabled) device->async_virtual_hid_pointing_initialize(true);
        else device->async_virtual_hid_pointing_terminate();
    } catch (...) {
        pointer.ready = false;
    }
}

bool focusPointerReady() { return pointer.enabled && pointer.ready; }

bool requestKeyboardFocus() {
    if (!device || !keyboardReady() || !focusPointerReady()) return false;
    // Don't issue a side button while a physical mouse press is in progress.
    for (unsigned i = 0; i < 8; ++i) {
        if (CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, static_cast<CGMouseButton>(i))) return false;
    }
    try {
        focusPulse([](const auto& r) { device->async_post_report(r); },
                   [](auto t) { std::this_thread::sleep_for(t); });
        return keyboardReady() && focusPointerReady();
    } catch (...) {
        try { device->async_virtual_hid_pointing_reset(); } catch (...) {}
        return false;
    }
}

bool keyboardPost(uint16_t usage, uint8_t modifiers, bool function,
                  bool (^afterFn)(void) __attribute__((noescape))) {
    if (!device || !keyboardReady() || !usage || modifiers > 15) return false;
    try {
        return chord(usage, modifiers, function,
                     [](const auto& r) { device->async_post_report(r); },
                     [](auto t) { std::this_thread::sleep_for(t); },
                     [afterFn] { return keyboardReady() && afterFn(); }) && keyboardReady();
    } catch (...) {
        try { device->async_virtual_hid_keyboard_reset(); } catch (...) {}
        return false;
    }
}

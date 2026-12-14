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
std::atomic<bool> ready(false);
std::atomic<bool> wants_pointer(false);
std::atomic<bool> pointer_ready(false);
std::unique_ptr<service::client> device;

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

template <class Submit, class Delay>
void chord(uint16_t usage, uint8_t modifiers, bool function, Submit submit, Delay delay) {
    if (function) {
        report::apple_vendor_top_case_input fn;
        fn.keys.insert(type_safe::get(pqrs::hid::usage::apple_vendor_top_case::keyboard_fn));
        submit(fn);
        delay(8ms);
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
}
}

bool keyboardStart() {
    if (device) return true;
    try {
        pqrs::dispatcher::extra::initialize_shared_dispatcher(
            pqrs::osx::autorelease_pool::execute_with_autorelease_pool);
        auto client = std::make_unique<service::client>();
        // The library reconnects the socket itself. Initialize this client's
        // keyboard on every new connection, including after a daemon restart.
        client->connected.connect([sender = client.get()] {
            ready = false;
            pointer_ready = false;
            service::virtual_hid_keyboard_parameters params;
            params.set_country_code(pqrs::hid::country_code::us);
            sender->async_virtual_hid_keyboard_initialize(params);
            if (wants_pointer) sender->async_virtual_hid_pointing_initialize();
        });
        client->closed.connect([] { ready = false; pointer_ready = false; });
        client->virtual_hid_keyboard_ready.connect([](bool value) { ready = value; });
        client->virtual_hid_pointing_ready.connect([](bool value) { pointer_ready = value && wants_pointer; });
        client->async_start();
        device = std::move(client);
        return true;
    } catch (...) {
        ready = false;
        return false;
    }
}

bool keyboardReady() { return ready.load(); }

void enableFocusPointer(bool enabled) {
    if (wants_pointer.exchange(enabled) == enabled) return;
    pointer_ready = false;
    if (!device) return;
    try {
        if (enabled) device->async_virtual_hid_pointing_initialize(true);
        else device->async_virtual_hid_pointing_terminate();
    } catch (...) {
        wants_pointer = false;
    }
}

bool focusPointerReady() { return wants_pointer && pointer_ready; }

bool requestRemoteFocus() {
    if (!device || !ready || !focusPointerReady()) return false;
    // Don't issue a side button while a physical mouse press is in progress.
    for (unsigned i = 0; i < 8; ++i) {
        if (CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, static_cast<CGMouseButton>(i))) return false;
    }
    try {
        focusPulse([](const auto& r) { device->async_post_report(r); },
                   [](auto t) { std::this_thread::sleep_for(t); });
        return ready && focusPointerReady();
    } catch (...) {
        try { device->async_virtual_hid_pointing_reset(); } catch (...) {}
        return false;
    }
}

bool keyboardPost(uint16_t usage, uint8_t modifiers, bool function) {
    if (!device || !ready || !usage || modifiers > 15) return false;
    try {
        chord(usage, modifiers, function,
              [](const auto& r) { device->async_post_report(r); },
              [](auto t) { std::this_thread::sleep_for(t); });
        return ready.load();
    } catch (...) {
        try { device->async_virtual_hid_keyboard_reset(); } catch (...) {}
        return false;
    }
}

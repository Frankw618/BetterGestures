#include "KeyboardClient.h"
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
std::unique_ptr<service::client> device;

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
            service::virtual_hid_keyboard_parameters params;
            params.set_country_code(pqrs::hid::country_code::us);
            sender->async_virtual_hid_keyboard_initialize(params);
        });
        client->closed.connect([] { ready = false; });
        client->virtual_hid_keyboard_ready.connect([](bool value) { ready = value; });
        client->async_start();
        device = std::move(client);
        return true;
    } catch (...) {
        ready = false;
        return false;
    }
}

bool keyboardReady() { return ready.load(); }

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

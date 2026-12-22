#include "input.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace {
template <typename T> void put(RemoteInput::Bytes& out, T value) {
    for (size_t i = 0; i < sizeof(T); ++i) out.push_back((uint8_t)(value >> (8 * i)));
}

void putFloat(RemoteInput::Bytes& out, float value) {
    uint32_t bits;
    std::memcpy(&bits, &value, 4);
    put(out, bits);
}
}  // namespace

const char* RemoteInput::codeName(int s) {
    static const char* const letters[] = {"KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ", "KeyK", "KeyL", "KeyM",
        "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
        "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8", "Digit9", "Digit0",
        "Enter", "Escape", "Backspace", "Tab", "Space", "Minus", "Equal", "BracketLeft", "BracketRight", "Backslash", "Backslash",
        "Semicolon", "Quote", "Backquote", "Comma", "Period", "Slash", "CapsLock",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12", "PrintScreen", "ScrollLock", "Pause",
        "Insert", "Home", "PageUp", "Delete", "End", "PageDown", "ArrowRight", "ArrowLeft", "ArrowDown", "ArrowUp", "NumLock",
        "NumpadDivide", "NumpadMultiply", "NumpadSubtract", "NumpadAdd", "NumpadEnter", "Numpad1", "Numpad2", "Numpad3", "Numpad4",
        "Numpad5", "Numpad6", "Numpad7", "Numpad8", "Numpad9", "Numpad0", "NumpadDecimal", "IntlBackslash", "ContextMenu", nullptr, "NumpadEqual",
        "F13", "F14", "F15", "F16", "F17", "F18", "F19", "F20", "F21", "F22", "F23", "F24"};
    static const char* const modifiers[] = {"ControlLeft", "ShiftLeft", "AltLeft", "MetaLeft", "ControlRight", "ShiftRight", "AltRight", "MetaRight"};
    if (s >= 4 && s < 4 + (int)(sizeof(letters) / sizeof(*letters))) return letters[s - 4];
    if (s >= 224 && s < 232) return modifiers[s - 224];
    switch (s) {
    case 127: return "AudioVolumeMute";
    case 128: return "AudioVolumeUp";
    case 129: return "AudioVolumeDown";
    case 133: return "NumpadComma";
    case 135: return "IntlRo";
    case 137: return "IntlYen";
    case 144: return "Lang1";
    case 145: return "Lang2";
    default: return nullptr;
    }
}

bool RemoteInput::key(int scancode, bool down, uint8_t mods, bool repeated) {
    const char* name = codeName(scancode);
    if (!name) return false;
    if (down) keys_.insert(scancode);
    else if (!keys_.erase(scancode)) return true;
    Bytes out = {(uint8_t)(down ? 5 : 6), mods, (uint8_t)repeated, (uint8_t)std::strlen(name)};
    out.insert(out.end(), name, name + std::strlen(name));
    send(out, false);
    return true;
}

void RemoteInput::at(double x, double y) {
    auto scale = [](double v) { return (uint16_t)std::lround(std::clamp(v, 0.0, 1.0) * 65535.0); };
    x_ = scale(x);
    y_ = scale(y);
}

void RemoteInput::pointer(uint8_t tag, uint8_t mods, int button, bool replaceable) {
    Bytes out = {tag, mods};
    if (button >= 0) out.push_back((uint8_t)button);
    put(out, x_);
    put(out, y_);
    put(out, ++seq_);
    send(out, replaceable);
}

void RemoteInput::move(double x, double y, uint8_t mods) {
    at(x, y);
    pointer(1, mods, -1, buttons_.empty());
}

void RemoteInput::button(double x, double y, uint8_t button, bool down, uint8_t mods) {
    at(x, y);
    if (down) buttons_.insert(button);
    else if (!buttons_.erase(button)) return;
    pointer(down ? 2 : 3, mods, button, false);
}

void RemoteInput::wheel(float dx, float dy, uint8_t mods) {
    Bytes out = wheelPhase ? Bytes{7, mods, 2, 0, 0} : Bytes{4, mods, 2};
    put(out, x_);
    put(out, y_);
    putFloat(out, dx);
    putFloat(out, dy);
    send(out, true);
}

void RemoteInput::release() {
    while (!keys_.empty()) key(*keys_.begin(), false, 0, false);
    while (!buttons_.empty()) {
        uint8_t b = *buttons_.begin();
        buttons_.erase(b);
        pointer(3, 0, b, false);
    }
}

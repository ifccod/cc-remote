#pragma once
#include <cstdint>
#include <functional>
#include <set>
#include <string>
#include <vector>

// 键鼠报文，格式与 viewer-macos/Input.swift 一致。
class RemoteInput {
public:
    enum Mod : uint8_t { Shift = 1, Control = 2, Alt = 4, Meta = 8, CapsLock = 16 };
    using Bytes = std::vector<uint8_t>;

    // replaceable 为真的报文可以走 mouse 通道。
    std::function<void(const Bytes&, bool replaceable)> send = [](const Bytes&, bool) {};
    bool wheelPhase = false;

    // SDL 扫描码（USB HID 用法）对应的浏览器 code 名，没有则为空。
    static const char* codeName(int scancode);

    bool key(int scancode, bool down, uint8_t mods, bool repeated);
    void move(double x, double y, uint8_t mods);
    // button 用浏览器编号：0 左、1 中、2 右、3 后退、4 前进。
    void button(double x, double y, uint8_t button, bool down, uint8_t mods);
    // 单位为滚动格数，向右、向下为正。
    void wheel(float dx, float dy, uint8_t mods);
    void release();

private:
    void at(double x, double y);
    void pointer(uint8_t tag, uint8_t mods, int button, bool replaceable);

    std::set<int> keys_;
    std::set<uint8_t> buttons_;
    uint32_t seq_ = 0;
    uint16_t x_ = 0, y_ = 0;
};

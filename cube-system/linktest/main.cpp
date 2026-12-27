// SPI link test: hard bit patterns, a moving bar and a frame counter at 60 fps.
// Wrong pixels, shifted rows or flicker point to transfer errors.
#include <cube/cube.h>

#include <cstdio>

class LinkTest : public cube::CubeApp {
public:
    LinkTest() : cube::CubeApp("linktest", 60) {}

    bool loop() override {
        char text[16];
        std::snprintf(text, sizeof text, "%06u", frame_);
        for (int f = 0; f < 6; ++f) {
            const auto face = static_cast<cube::ScreenNumber>(f);
            auto& s = screen(face);
            s.clear();
            for (int y = 20; y < 64; ++y) {
                for (int x = 0; x < 64; ++x) {
                    // Top half: alternating bits (RGB565 0xAD55 / 0x52AA).
                    // Bottom half: static colour bars.
                    cube::Color c;
                    if (y < 42) {
                        c = ((x + y) & 1) != 0 ? cube::Color{168, 168, 168} : cube::Color{80, 84, 80};
                    } else {
                        const int bar = x / 16;
                        c = cube::Color{static_cast<std::uint8_t>(bar == 0 || bar == 3 ? 160 : 0),
                                        static_cast<std::uint8_t>(bar == 1 || bar == 3 ? 160 : 0),
                                        static_cast<std::uint8_t>(bar == 2 || bar == 3 ? 160 : 0)};
                    }
                    s.setPixel(x, y, c);
                }
            }
            const int bar = static_cast<int>(frame_ % 64);
            for (int y = 10; y < 64; ++y) s.setPixel(bar, y, cube::Color::white());
            drawText(face, {cube::Font::centered, 2}, cube::Color::white(), text);
        }
        // Frozen: every frame is identical, so any movement is a transfer fault.
        if (!params().getBool("freeze")) ++frame_;
        return true;
    }

private:
    unsigned frame_ = 0;
};

int main() {
    LinkTest app;
    return cube::run(app);
}

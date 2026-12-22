/* Two-process interoperability probe. The test runner connects anonymous
 * pipes, so neither session description is ever printed to a terminal/log. */
#include "tailrtc_client.h"
#include "tailrtc_client_os.h"
#include "test_common.h"

#include <stdatomic.h>
#include <string.h>
#if defined(_WIN32)
#include <fcntl.h>
#include <io.h>
#endif

static atomic_int input_open, mouse_open, mouse_received, received, video, audio;
static tailrtc_video_codec_t expected_codec;
static uint16_t audio_seq;
static const uint8_t marker[] = {0xF5, 'm', 0, 0xFF};
static const uint8_t opus[] = {0xFC, 0xFF, 0xFE};
static const char *loopback = "127.0.0.1";
static char offer[16384], answer[16384];

static void read_description(char *buf, size_t cap)
{
    unsigned char n[2];
    CHECK(fread(n, 1, 2, stdin) == 2);
    size_t size = (size_t)n[0] * 256 + n[1];
    CHECK(size > 0 && size < cap && fread(buf, 1, size, stdin) == size);
    buf[size] = '\0';
}

static void write_description(const char *buf)
{
    size_t size = strlen(buf);
    CHECK(size > 0 && size < 16384);
    unsigned char n[] = {(unsigned char)(size >> 8), (unsigned char)size};
    CHECK(fwrite(n, 1, 2, stdout) == 2 && fwrite(buf, 1, size, stdout) == size);
    CHECK(fflush(stdout) == 0);
}

static void wait_until(atomic_int *flag, int target)
{
    uint64_t start = tailrtc_os_mono_ms();
    while (atomic_load(flag) < target) {
        CHECK(tailrtc_os_mono_ms() - start < 8000);
        tailrtc_os_sleep_ms(2);
    }
}

static void opened(void *user, const char *label)
{
    (void)user;
    if (!strcmp(label, "input")) atomic_store(&input_open, 1);
    if (!strcmp(label, "mouse")) atomic_store(&mouse_open, 1);
}

static void host_message(void *user, const uint8_t *data, size_t len)
{
    (void)user;
    if (len == sizeof(marker) && !memcmp(data, marker, len)) atomic_fetch_add(&mouse_received, 1);
    if (len == 5 && !memcmp(data, "ready", len)) atomic_store(&received, 1);
    if (len == 4 && !memcmp(data, "done", len)) atomic_store(&received, 2);
}

static void client_message(void *user, const char *label, const uint8_t *data, size_t len, int binary)
{
    (void)user;
    CHECK(!binary && !strcmp(label, "input") && len == 3 && !memcmp(data, "ack", len));
    atomic_fetch_add(&received, 1);
}

static void client_video(void *user, tailrtc_video_codec_t codec, const uint8_t *data, size_t len,
                         uint32_t timestamp, int key)
{
    (void)user;
    int index = atomic_load(&video);
    CHECK(codec == expected_codec && (key != 0) == (index == 0));
    CHECK(timestamp == (uint32_t)(UINT32_MAX - 2999u + (uint32_t)index * 3000u));
    CHECK(len >= 1604 && data[len - 1] == (uint8_t)(index + 1));
    CHECK(data[len - 1600] == (expected_codec == TAILRTC_CODEC_H265 ?
                              (index ? 0x02 : 0x26) : (index ? 0x41 : 0x65)));
    CHECK(!memcmp(data + len - 1604, "\0\0\0\1", 4));
    atomic_fetch_add(&video, 1);
}

static void client_audio(void *user, const uint8_t *data, size_t len, uint16_t seq, uint32_t timestamp)
{
    (void)user;
    if (atomic_load(&audio)) CHECK(seq == (uint16_t)(audio_seq + 1u));
    audio_seq = seq;
    CHECK(timestamp == (uint32_t)(UINT32_MAX - 959u + (uint32_t)atomic_load(&audio) * 960u));
    CHECK(len == sizeof(opus) && !memcmp(data, opus, len));
    atomic_fetch_add(&audio, 1);
}

static void run_host(const char *codec)
{
    tailrtc_config_t config = {0};
    config.on_datachannel_open = opened;
    config.on_datachannel_message = host_message;
    tailrtc_t *host = tailrtc_create(&config);
    CHECK(host);
    read_description(offer, sizeof(offer));
    tailrtc_set_preferred_codec(host, codec);
    CHECK(tailrtc_handle_offer(host, offer, &loopback, 1, answer, sizeof(answer)) == 0);
    write_description(answer);
    wait_until(&input_open, 1);
    wait_until(&mouse_open, 1);
    wait_until(&received, 1);
    wait_until(&mouse_received, 1);
    CHECK(tailrtc_send_datachannel(host, "ack", 3) == 0);

    static const uint8_t sps[] = {0x67, 0x64, 0, 0x32, 0xAC, 0xD9, 0x40, 0x50};
    static const uint8_t pps[] = {0x68, 0xEB, 0xEC, 0xB2};
    static const uint8_t vps265[] = {0x40, 1, 12, 1, 0xFF, 0xFF, 1, 0x60};
    static const uint8_t sps265[] = {0x42, 1, 1, 1, 0x60, 0, 0, 3, 0, 0x90};
    static const uint8_t pps265[] = {0x44, 1, 0xC1, 0x72, 0xB4, 0x62, 0x40};
    for (unsigned i = 0; i < 10; ++i) {
        uint8_t picture[1604];
        memset(picture, 0xAB, sizeof(picture));
        picture[0] = picture[1] = 0;
        picture[2] = 6;
        picture[3] = 64;
        if (expected_codec == TAILRTC_CODEC_H265) {
            picture[4] = i ? 0x02 : 0x26;
            picture[5] = 1;
        } else {
            picture[4] = i ? 0x41 : 0x65;
        }
        picture[sizeof(picture) - 1] = (uint8_t)(i + 1);
        tailrtc_video_frame_t frame = {0};
        frame.codec = expected_codec;
        frame.data = picture;
        frame.len = sizeof(picture);
        frame.is_avcc = 1;
        frame.rtp_timestamp_90khz = UINT32_MAX - 2999u + i * 3000u;
        frame.is_keyframe = i == 0;
        if (!i && expected_codec == TAILRTC_CODEC_H265) {
            frame.vps = vps265; frame.vps_len = sizeof(vps265);
            frame.sps = sps265; frame.sps_len = sizeof(sps265);
            frame.pps = pps265; frame.pps_len = sizeof(pps265);
        } else if (!i) {
            frame.sps = sps; frame.sps_len = sizeof(sps);
            frame.pps = pps; frame.pps_len = sizeof(pps);
        }
        CHECK(tailrtc_send_video_frame_ex(host, &frame) > 0);
        CHECK(tailrtc_send_audio_packet(host, opus, sizeof(opus), UINT32_MAX - 959u + i * 960u) == 0);
        tailrtc_os_sleep_ms(25);
    }
    wait_until(&received, 2);
    CHECK(atomic_load(&mouse_received) == 1);
    tailrtc_destroy(host);
}

static void run_client(const char *codec)
{
    tailrtc_client_config_t config = {0};
    config.on_datachannel_open = opened;
    config.on_datachannel_message = client_message;
    config.on_video_frame = client_video;
    config.on_audio_packet = client_audio;
    tailrtc_client_t *client = tailrtc_client_create(&config);
    CHECK(client);
    CHECK(tailrtc_client_create_offer(client, codec, 1, loopback, offer, sizeof(offer)) > 0);
    write_description(offer);
    read_description(answer, sizeof(answer));
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    wait_until(&input_open, 1);
    wait_until(&mouse_open, 1);
    CHECK(tailrtc_client_send(client, "input", (const uint8_t *)"ready", 5, 0) == 0);
    CHECK(tailrtc_client_send(client, "mouse", marker, sizeof(marker), 1) == 0);
    wait_until(&received, 1);
    wait_until(&video, 10);
    wait_until(&audio, 10);
    tailrtc_client_stats_t stats = {0};
    tailrtc_client_get_stats(client, &stats);
    CHECK(stats.path == TAILRTC_PATH_LOOPBACK && stats.dtls_connected && stats.sctp_connected);
    CHECK(stats.frames_received == 10 && stats.audio_packets_received == 10 && !stats.packets_lost);
    CHECK(tailrtc_client_send(client, "input", (const uint8_t *)"done", 4, 0) == 0);
    tailrtc_os_sleep_ms(100);
    tailrtc_client_destroy(client);
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
#if defined(_WIN32)
    if (_isatty(_fileno(stdout)) || _isatty(_fileno(stdin))) return 2;
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
#else
    if (isatty(STDOUT_FILENO) || isatty(STDIN_FILENO)) return 2;
#endif
    /* The runner must identify itself before either side generates secrets. */
    if (getchar() != 'T') return 2;
    for (int i = 0; i < 2; ++i) {
        /* A new session must not inherit transport, codec or channel state. */
        atomic_store(&input_open, 0);
        atomic_store(&mouse_open, 0);
        atomic_store(&mouse_received, 0);
        atomic_store(&received, 0);
        atomic_store(&video, 0);
        atomic_store(&audio, 0);
        expected_codec = i ? TAILRTC_CODEC_H265 : TAILRTC_CODEC_H264;
        const char *codec = i ? "H265" : "H264";
        if (strcmp(argv[1], "host") == 0) run_host(codec);
        else if (strcmp(argv[1], "client") == 0) run_client(codec);
        else return 2;
    }
    return 0;
}

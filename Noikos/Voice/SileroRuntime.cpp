#include "SileroRuntime.h"
#include <onnxruntime_cxx_api.h>
#include <cmath>
#include <map>
#include <vector>

// The Release archive contains only graphs and data. Nothing downloaded is
// run as a script. Keep the sessions warm during a conversation, on CPU.
struct NoikosSilero {
    std::string root;
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "NoikosSilero"};
    Ort::MemoryInfo memory = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    Ort::SessionOptions options;
    std::map<std::string, Ort::Session> sessions;
    std::vector<Ort::Value> outputs;

    explicit NoikosSilero(const char *path) : root(path) {
        options.SetIntraOpNumThreads(2);
        options.SetInterOpNumThreads(1);
        options.AddConfigEntry("session.intra_op.allow_spinning", "0");
        options.DisableCpuMemArena();
        options.DisableMemPattern();
    }

    Ort::Session &session(const char *name) {
        auto path = root + "/" + name;
        return sessions.try_emplace(path, env, path.c_str(), options).first->second;
    }

    template<typename T>
    Ort::Value tensor(const T *data, size_t count, std::initializer_list<int64_t> shape) {
        // ORT wraps the input for this synchronous run without modifying its contents.
        return Ort::Value::CreateTensor<T>(memory, const_cast<T *>(data), count, shape.begin(), shape.size());
    }

    void publish(size_t index, SileroFloats *dest) {
        auto &value = outputs.at(index);
        auto info = value.GetTensorTypeAndShapeInfo();
        if (info.GetElementType() != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT || !info.GetElementCount())
            throw std::runtime_error("Invalid Silero output");
        *dest = {value.GetTensorData<float>(), info.GetElementCount()};
    }
};

NoikosSilero *NoikosSileroCreate(const char *path) {
    try { return new NoikosSilero(path); }
    catch (...) { return nullptr; }
}

void NoikosSileroDestroy(NoikosSilero *runtime) { delete runtime; }

bool NoikosSileroStress(NoikosSilero *s, const int64_t *ids, size_t count,
                        const int64_t *offsets, size_t words, SileroFloats *stress, SileroFloats *yo) {
    if (!count || !words) return false;
    try {
        Ort::Value input[] = { s->tensor(ids, count, {int64_t(count)}),
                               s->tensor(offsets, words, {int64_t(words)}) };
        const char *names[] = {"ind", "offsets"};
        const char *results[] = {"stress_logits", "yo_logits"};
        s->outputs = s->session("ngram_core.onnx").Run(Ort::RunOptions{}, names, input, 2, results, 2);
        s->publish(0, stress);
        s->publish(1, yo);
        return true;
    } catch (...) { return false; }
}

bool NoikosSileroHomographs(NoikosSilero *s, const int64_t *ids, size_t width,
                            const int64_t *starts, const int64_t *ends, size_t rows, SileroFloats *scores) {
    if (!width || !rows || width > 4096 || rows > 1024) return false;
    try {
        Ort::Value input[] = { s->tensor(ids, width * rows, {int64_t(rows), int64_t(width)}),
                               s->tensor(starts, rows, {int64_t(rows)}),
                               s->tensor(ends, rows, {int64_t(rows)}) };
        const char *names[] = {"input_ids", "homo_start_ids", "homo_end_ids"};
        const char *results[] = {"logits"};
        s->outputs = s->session("silero_stress.onnx").Run(Ort::RunOptions{}, names, input, 3, results, 1);
        s->publish(0, scores);
        return scores->count == rows;
    } catch (...) { return false; }
}

bool NoikosSileroSpeak(NoikosSilero *s, const int64_t *ids, size_t count, int64_t speaker, float speed,
                       bool (*cancelled)(void), SileroFloats *samples) {
    if (count < 3 || count > 512 || speaker < 0 || speaker > 4 || !(speed >= 0.65f && speed <= 1.5f)) return false;
    try {
        s->outputs.clear();
        std::vector<float> rate(count, speed), pitch(count, 1.f);
        const auto shape = {int64_t(1), int64_t(count)};
        Ort::Value input[] = {s->tensor(ids, count, shape), s->tensor(&speaker, 1, {1}),
                              s->tensor(rate.data(), count, shape), s->tensor(pitch.data(), count, shape)};
        const char *names[] = {"sequence", "speaker_ids", "durs_rate", "pitch_coefs"};
        const char *mel[] = {"mel"};
        const char *spectral[] = {"mag", "x", "y"};
        const char *output[] = {"audio"};
        Ort::RunOptions run;
        auto features = s->session("acoustic_v5_ru.onnx").Run(run, names, input, 4, mel, 1);
        if (cancelled()) return false;
        auto parts = s->session("vocoder_v5_ru.onnx").Run(run, mel, features.data(), 1, spectral, 3);
        if (cancelled()) return false;
        s->outputs = s->session("istft_48k.onnx").Run(run, spectral, parts.data(), 3, output, 1);
        s->publish(0, samples);
        return samples->count <= 48000 * 90;
    } catch (...) { return false; }
}

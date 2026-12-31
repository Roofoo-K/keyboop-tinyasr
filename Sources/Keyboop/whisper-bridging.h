// Bridging header — открывает C API whisper.cpp для Swift.
// Реальная reference: vendor/whisper.cpp/include/whisper.h
#ifndef KEYBOOP_WHISPER_BRIDGING_H
#define KEYBOOP_WHISPER_BRIDGING_H

#include "whisper.h"

#endif
#if defined(__arm64__)
#include "tinyasr.h"
#include "tinylid.h"
#endif

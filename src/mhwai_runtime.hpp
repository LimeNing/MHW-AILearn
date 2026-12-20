#pragma once

#include "ui/log_sink.hpp"

namespace mhw_aillearn::runtime {

bool start(ui::LogSink* sink);
void stop();

} // namespace mhw_aillearn::runtime

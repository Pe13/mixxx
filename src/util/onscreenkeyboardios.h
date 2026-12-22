#pragma once

#include "preferences/configobject.h"

class QInputMethodQueryEvent;

namespace mixxx {

/// Hides the on-screen keyboard, including the bar with shortcuts and suggestions
/// that iOS shows instead, as long as a hardware keyboard is connected.
namespace onscreenkeyboard {

const ConfigKey kHideConfigKey =
        ConfigKey(QStringLiteral("[Config]"), QStringLiteral("hide_onscreen_keyboard"));
constexpr bool kHideDefault = true;

/// Must be called from the main thread
void setHiddenWithHardwareKeyboard(bool hidden);

/// Amends the reply of the focused widget to a query of the platform's input
/// method, which configures the on-screen keyboard.
void handleInputMethodQuery(QInputMethodQueryEvent* pEvent);

} // namespace onscreenkeyboard

} // namespace mixxx

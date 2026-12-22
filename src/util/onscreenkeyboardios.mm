#include "util/onscreenkeyboardios.h"

#import <GameController/GameController.h>
#import <UIKit/UIKit.h>

#include <QGuiApplication>
#include <QInputMethod>
#include <QInputMethodQueryEvent>
#include <QVariantMap>

namespace {

// Defined by the iOS platform plugin of Qt, see qiosinputcontext.h
const QString kInputView = QStringLiteral("inputView");
const QString kHideShortcutsBar = QStringLiteral("hideShortcutsBar");

bool s_hidden = false;

void updateKeyboard() {
    if (qGuiApp) {
        qGuiApp->inputMethod()->update(Qt::ImPlatformData);
    }
}

void observeHardwareKeyboard() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSNotificationName name in @[
                 GCKeyboardDidConnectNotification,
                 GCKeyboardDidDisconnectNotification,
             ]) {
            [NSNotificationCenter.defaultCenter
                    addObserverForName:name
                                object:nil
                                 queue:NSOperationQueue.mainQueue
                            usingBlock:^(NSNotification*) {
                                updateKeyboard();
                            }];
        }
    });
}

} // namespace

namespace mixxx {

namespace onscreenkeyboard {

void setHiddenWithHardwareKeyboard(bool hidden) {
    observeHardwareKeyboard();
    if (s_hidden != hidden) {
        s_hidden = hidden;
        updateKeyboard();
    }
}

void handleInputMethodQuery(QInputMethodQueryEvent* pEvent) {
    if (!s_hidden || !(pEvent->queries() & Qt::ImPlatformData) ||
            GCKeyboard.coalescedKeyboard == nil) {
        return;
    }
    QVariantMap platformData = pEvent->value(Qt::ImPlatformData).toMap();
    if (platformData.contains(kInputView)) {
        // Not a keyboard, e.g. the picker of a native menu
        return;
    }
    // Shown in place of the keyboard
    static UIView* s_pEmptyView = [[UIView alloc] initWithFrame:CGRectZero];
    platformData.insert(kInputView,
            QVariant::fromValue(
                    static_cast<void*>((__bridge void*)s_pEmptyView)));
    platformData.insert(kHideShortcutsBar, true);
    pEvent->setValue(Qt::ImPlatformData, platformData);
}

} // namespace onscreenkeyboard

} // namespace mixxx

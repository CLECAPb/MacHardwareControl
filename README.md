# Hardware Control

<p align="center">
  <img src="Logo/icon.png" width="160" alt="Hardware Control icon">
</p>

**Hardware Control** — нативная утилита для macOS (SwiftUI + C/IOKit) для управления
процессором, графикой и вентиляторами Mac. В основном создана для компьютеров мак с
процессорами Intel.

> **English (short):** Hardware Control is a native macOS utility for Intel Macs that
> controls active CPU cores on the fly, switches the macOS graphics mode (Auto / Integrated /
> Discrete), and monitors and controls AppleSMC fans with per-fan temperature curves. It
> adapts to the Mac's hardware, has English (default) and Russian UI, and lets you choose
> between an administrator password for every change or a one-time background helper.
> Apple Silicon is mostly unsupported (temperature display only).

Возможности:

- **«Процессор»** — отключает и включает физические ядра Intel CPU на лету, без перезагрузки,
  kext'ов и отключения SIP.
- **«Графика»** — показывает видеокарты и живые датчики (загрузка, частоты, потребление,
  температура, видеопамять, вентиляторы) и переключает режим графики macOS:
  «Авто» / «Только встроенная» / «Только дискретная».
- **«Вентиляторы»** — мониторинг температур CPU и GPU отдельно, оборотов каждого
  вентилятора, график кривой «обороты от температуры» отдельно для каждого вентилятора,
  режимы **Авто / Ручной / Максимум**.
- **«Menu Bar»** — температуры CPU и GPU, выбор числа
  ядер, режим видеокарты, режим вентиляторов, выбор отображаемого параметра в строке
  меню

## Установка

- **`Hardware Control.app`** перетащить в «Программы».


## Поддерживаемые версии macOS

- Приложение собрано с минимальной версией **macOS 10.15 Catalina** (Intel x86_64).
- **macOS 13 Ventura и новее** (включая Sequoia) — современный интерфейс SwiftUI: вкладки в заголовке окна, `MenuBarExtra`, группированная форма.
- **macOS 10.15–12** — совместимый интерфейс AppKit с теми же разделами, верхней панелью и настройками.
- Управление ядрами доступно только на Intel Mac с **macOS 15+** (нужны XNU-вызовы `processor_exit`/`processor_start`); на более старых системах вкладка «Процессор» скрывается, графика и вентиляторы работают через `gpuctl` и AppleSMC.

## Обновления

Приложение автоматически проверяет обновления в облаке при запуске и раз в 6 часов, а также по кнопке «Проверить обновления» в настройках (шестерёнка → «Обновления»). Манифест обновления подписан Ed25519-ключом разработчика, архив дополнительно проверяется по SHA-256. Новую версию можно скачать и установить прямо из настроек — приложение перезапустится автоматически.

- Лента обновлений: `http://45.144.178.5/updates/latest.json`
- Автопроверку можно выключить в настройках.

## Поддержка

Hardware Control бесплатен и открыт. Внизу окна есть плашка со ссылками «Звезда на GitHub» и «Поддержать» (сервис Tribute — выплаты в рублях): https://web.tribute.tg/d/X10

## История изменений

Список версий и изменений: [CHANGELOG.md](CHANGELOG.md).


# TinyDictation для Windows 10/11 — установочный файл и сборка

---

## Способ 1: Собрать один установочный файл `TinyDictation-Setup.exe` в облаке (через GitHub Actions, без Windows-ПК)

В проекте уже настроен workflow [`.github/workflows/build-windows-installer.yml`](../.github/workflows/build-windows-installer.yml):
1. Залейте проект в репозиторий на GitHub.
2. Откройте вкладку **Actions → Build Windows Installer → Run workflow**.
3. Через ~3–4 минуты скачайте артефакт **`TinyDictation-Windows-Installer`** — внутри будет готовый однофайловый установщик **`TinyDictation-Setup.exe`**.

Что делает **`TinyDictation-Setup.exe`** при запуске на любом Windows 10/11 (права администратора не требуются):
- Устанавливает `TinyDictation.exe` со встроенной иконкой в `%LOCALAPPDATA%\TinyDictation\`.
- Во время установки **автоматически скачивает и распаковывает** официальные модели `speech.model` (TinyASR `en-ru-uk`) и `vad.model` (Silero VAD) прямо в папку рядом с `TinyDictation.exe`.
- Создаёт ярлыки в меню «Пуск» и на рабочем столе, умеет добавлять автозапуск Windows и корректно удаляется через «Установленные приложения».

---

## Способ 2: Собрать `TinyDictation-Setup.exe` локально на Windows

1. Установите Rust и C++ Build Tools (один раз в PowerShell):
   ```powershell
   winget install Rustlang.Rustup
   winget install Microsoft.VisualStudio.2022.BuildTools --override "--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
   ```
2. Перезапустите PowerShell, перейдите в папку проекта и запустите:
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\windows\build_installer.ps1
   ```
   Скрипт сам скомпилирует `TinyDictation.exe`, при необходимости поставит **Inno Setup 6** через `winget` и соберёт готовый однофайловый установщик:
   **`windows\dist\TinyDictation-Setup.exe`**.

---

## Способ 3: Быстрая установка двойным кликом из папки проекта

Если на Windows уже стоят Rust + C++ Build Tools, просто дважды кликните по файлу:
- **`windows\Install-TinyDictation.cmd`**

Он автоматически соберёт `TinyDictation.exe`, скачает `speech.model` и `vad.model` рядом с ним, создаст ярлыки и запустит приложение.

---

## Управление
- **`F8`** — включить / выключить диктовку (появляется прозрачная стеклянная строка над курсором).
- **`Enter`** — вставить распознанный текст в активное поле и закрыть строку.

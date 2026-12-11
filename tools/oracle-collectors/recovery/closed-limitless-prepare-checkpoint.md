# Первая контрольная точка Limitless

Патч [closed-limitless-prepare-checkpoint.patch](closed-limitless-prepare-checkpoint.patch) применяется к собранному закрытому `profile-entry.py` после пакетов свежего чтения, резервного источника и финализации. Исходный SHA256 `2cb70d1ba89670b0b0bed7c8a2cd4344a8b0446fa9ef11ce2af1493d74475819`. SHA256 результата `e2032e0bc62ba965667099680b970393b2a10dd4a23f23479c470fbab6588868`.

После подтверждения C06 и подготовки финансового назначения контроллер получает согласованный блок Base, созданный до активации сессии. Для первого окна свежего сбора выполните `python3 profile-entry.py "$session_profile" --prepare-limitless-checkpoint`. Продолжите штатным `--fresh-limitless` после успешного выхода и передачи эксклюзивной блокировки. Подготовка сверяет хеш и время у двух свидетелей Base, проверяет владельца и настройки, сохраняет начальный курсор и при повторе проверяет прежний файл. Режим `--check` выполняет сверку без записи.

Из каталога собранного закрытого runtime:

```sh
shasum -a 256 profile-entry.py
git apply --check /path/to/closed-limitless-prepare-checkpoint.patch
git apply /path/to/closed-limitless-prepare-checkpoint.patch
python3 /path/to/verify-closed-limitless-prepare.py profile-entry.py closed_limitless_checkpoint.py
```

Локальная проверка использует временный файл и ответы двух фиктивных свидетелей. Она подтверждает создание с согласованным якорем, сохранение прежних байтов при повторе и отказ при несовпадении владельца или хеша. Свежая сделка, виртуальная покупка и работа брокера требуют отдельной сквозной приёмки.

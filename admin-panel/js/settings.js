// Settings Module - Simplified (no med/tech fields)
const Settings = {
    FIELDS: [
        'org-name', 'ogrn', 'inn', 'phone', 'address'
    ],

    KEY_MAP: {
        'org-name': 'orgName',
        'ogrn': 'ogrn',
        'inn': 'inn',
        'phone': 'phone',
        'address': 'address'
    },

    async loadSettings() {
        try {
            const doc = await db.collection('settings').doc('company').get();
            if (!doc.exists) return;
            const data = doc.data();
            for (const field of Settings.FIELDS) {
                const el = document.getElementById('setting-' + field);
                if (el) el.value = data[Settings.KEY_MAP[field]] || '';
            }
            const activeEl = document.getElementById('setting-active');
            // Поле могло ещё не существовать — тогда сервис считается включённым.
            if (activeEl) activeEl.checked = data.active !== false;
        } catch (error) {
            console.error('Error loading settings:', error);
        }
    },

    init() {
        document.getElementById('settings-form').addEventListener('submit', (e) => {
            e.preventDefault();
            Settings.saveSettings();
        });
    },

    async saveSettings() {
        try {
            const payload = {
                updatedAt: firebase.firestore.FieldValue.serverTimestamp()
            };
            for (const field of Settings.FIELDS) {
                const el = document.getElementById('setting-' + field);
                payload[Settings.KEY_MAP[field]] = el ? el.value : '';
            }
            const activeEl = document.getElementById('setting-active');
            const turningOff = activeEl && !activeEl.checked;
            if (activeEl) payload.active = activeEl.checked;
            await db.collection('settings').doc('company').set(payload, { merge: true });

            // При выключении сервиса также гасим «автодопуск» у всех медиков и
            // мастеров: новая revision делает старые индивидуальные галочки
            // недействительными (см. Checks.enabledFor), пока админ не включит
            // автодопуск заново из вкладки «Допуск на линию». Это перекрывает
            // и автоматическую выдачу через Cloudflare Worker (по cron).
            if (turningOff) {
                const batch = db.batch();
                for (const role of ['medic', 'mechanic']) {
                    batch.set(db.collection('settings').doc('autoIssue-' + role),
                        { enabled: false, revision: crypto.randomUUID() });
                }
                await batch.commit();
            }

            showToast('Настройки сохранены!' + (turningOff ? ' Автодопуск у медиков/мастеров отключён.' : ''), 'success');
        } catch (error) {
            console.error('Error saving settings:', error);
            showToast('Ошибка сохранения настроек', 'error');
        }
    }
};

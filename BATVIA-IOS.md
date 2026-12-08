# Batvia Dub — iOS 17+
Türkçe odaklı VoiceStudio türevi. Kaynak lisansı AGPL-3.0; mevcut telif ve lisans bildirimleri korunur. Model lisansları ayrıdır. Ses klonlama yalnızca yetkili kayıtlarla.
- App: com.batvia.dub
- Share: com.batvia.dub.shareextension
- Widget: com.batvia.dub.workspacewidget
- App Group (app + share): group.com.batvia.dub
- Native framework hazırlığı: mobile/native/ios/build.sh ios
- İlk kontrol: Actions > Batvia Dub - iOS build check > Run workflow (imza gerekmez).
- TestFlight: App Store Connect uygulamasını ve Developer kimliklerini oluştur, grubu app/share için etkinleştir. app-store-connect ortamına APP_STORE_CONNECT_KEY_ID, APP_STORE_CONNECT_ISSUER_ID, APP_STORE_CONNECT_API_KEY, APPLE_TEAM_ID, DUB_SIGNING_P12_BASE64, DUB_SIGNING_P12_PASSWORD secrets ekle. Mevcut Apple Distribution P12 kimliği kullanılır; API yalnızca eksik Batvia Dub App Store profillerini oluşturur, sertifikaları değiştirmez. Background GPU yetkisi profilde yoksa beta ön planda çalışır. Actions > Batvia Dub - iOS TestFlight > external. Beta App Review gerekir.
- iPhone model indirmeleri, bellek ve gerçek video testi henüz doğrulanmamıştır. Mevcut kaynakta çevrimdışı motor ve cihaz gereksinimleri korunur.

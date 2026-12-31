# LiquidGlassFix

Tweak phụ trợ (companion tweak) cho **`com.nya.liquidglass` (0.3.x)** trên **iOS 15+ / Dopamine RootHide** (`arm64` + `arm64e`, đã tối ưu cho **iPhone 7 iOS 15.8.8**).

## Các lỗi được sửa
1. **Hiệu ứng trắng mờ (`LGScrollEdgeEffectView`) trong Sheet (ví dụ sheet *Tài khoản* của App Store):**
   - Ẩn `LGScrollEdgeEffectView` khi nằm bên trong modal sheet (`UIDropShadowView` / `UISheetPresentationController` / `pageSheet` / `formSheet`).
   - Giữ nguyên hiệu ứng trắng mờ trên màn hình chính phía sau sheet (ở thanh trạng thái) và đẩy lớp `LGScrollEdgeEffectView` ở cấp `UIWindow` ra phía sau sheet nếu cần.
2. **Header nền đen trên Facebook (*Thêm văn bản*, *Thư viện ảnh*) bị chữ/icon/status bar tối đen:**
   - **Không tắt LiquidGlass trong Facebook** — toàn bộ hiệu ứng kính ở trong app vẫn giữ nguyên.
   - Phát hiện các thanh header/navigation bar có nền đen/tối thật (dùng trait nền độc lập để tránh vòng lặp Dynamic Color), ép `LGChromeState.darkGlass = YES` và `overrideUserInterfaceStyle = UIUserInterfaceStyleDark`.
   - Đổi chữ tiêu đề và icon tối đơn sắc (`UILabel`, `UIButton`, `UIButtonConfiguration`, template `UIImageView`, bar buttons) sang màu trắng, giữ nguyên các nút màu (như nút **`Xong`** màu xanh).
   - Đồng bộ `preferredStatusBarStyle = UIStatusBarStyleLightContent` để hiện rõ giờ, sóng, Wi-Fi, pin trên nền đen.

## Cài đặt
1. Tải file `com.kamikaze.liquidglassfix_*_iphoneos-arm64e.deb` từ mục **Releases** (hoặc **Actions → Artifacts**).
2. Mở bằng **Sileo / Zebra / Filza** trên máy **Dopamine RootHide** và cài đặt.
3. Đảm bảo trong RootHide / cài đặt tweak đã bật inject cho **App Store** và **Facebook**, sau đó mở lại ứng dụng (hoặc respring).

## Build bằng Theos (RootHide)
```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

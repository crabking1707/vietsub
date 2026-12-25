# Cua Vietsub — App iOS Tự Động Dịch & Lồng Tiếng Video

Ứng dụng iOS thuần (SwiftUI + GPU CoreImage + AVFoundation) tối ưu chạy mượt cho cả **video dài 1–2 tiếng trở lên**, tự động:
1. Tách lời thoại & dịch sang tiếng Việt.
2. Tạo giọng lồng tiếng Việt AI (offline trên iPhone, tự căn tốc độ không đè thoại).
3. Làm mờ bo góc che sub gốc phía dưới bằng GPU iPhone.
4. Chèn chữ **Cua vietsub** ở góc trên bên trái + phụ đề Việt in hoa viền đen.
5. Lưu trực tiếp vào thư mục **`Tệp (Files) → Trên iPhone → Cua Vietsub`** gồm 2 thư mục `Video Đã Xong` và `Phụ Đề SRT`, hỗ trợ vuốt xoá / chọn xoá hàng loạt và dọn rác tạm 1 chạm.

## Cách tạo file `.ipa` miễn phí trên GitHub (để cài bằng ESign)

1. Tạo một Repository mới trên GitHub (ví dụ: `CuaVietsub-iOS`).
2. Giải nén file `CuaVietsub_iOS_GitHub.zip` và tải toàn bộ thư mục (`App/`, `.github/`, `project.yml`, `README.md`) lên nhánh `main` của Repo.
3. Vào tab **Actions** trên GitHub → chọn workflow **Build CuaVietsub IPA** (nếu chưa tự chạy thì bấm **Run workflow**).
4. Đợi khoảng 2–3 phút build xong → kéo xuống mục **Artifacts** → tải **`CuaVietsub-IPA`** về iPhone.
5. Giải nén ra file `CuaVietsub.ipa` và nhập vào **ESign** để ký & cài đặt!

## Mẹo để giọng lồng tiếng Việt trên iPhone hay nhất
Vào **Cài đặt iPhone → Trợ năng → Nội dung được đọc → Giọng nói → Tiếng Việt → Linh (Nâng cao / Enhanced)** tải về 1 lần, sau đó vào tab **Cài Đặt** trong app **Cua Vietsub** chọn giọng **Linh (Nâng cao)**.

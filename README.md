# Cua Vietsub v1.1 — iOS 15.0+ (Hỗ trợ iPhone 7 iOS 15.8.7 & iPhone 11 iOS 18.7.2)

## Bản sửa lỗi v1.1
- **Fix triệt để lỗi văng app khi bấm Bắt Đầu**: Sửa cấu hình `project.yml` không còn ghi đè `App/Info.plist` (giữ đầy đủ quyền `NSSpeechRecognitionUsageDescription`, `NSMicrophoneUsageDescription`, `UIFileSharingEnabled`), khóa chống gọi trùng continuation và giữ bộ nhớ an toàn cho `AVSpeechSynthesizer`.
- **Hỗ trợ cả iPhone 7 (iOS 15.8.7) và iPhone 11 (iOS 18.7.2)**: Hạ target xuống iOS 15.0, tự động giảm kích thước đoạn xuống 5 phút trên máy RAM 2GB để xử lý mượt video 1–2 tiếng không tràn RAM.
- **Giao diện dễ nhìn hơn**: Màn hình Tạo Video gọn trong 1 trang không cần cuộn, hiện ảnh thumbnail thật kèm chữ **Cua vietsub** & khung mờ trực tiếp, Thư Viện có nút chia sẻ & xoá ngay trên từng dòng, Cài Đặt không còn bị cắt chữ.

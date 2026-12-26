# Cua Vietsub v1.2 MAX TURBO — iOS 15.0+ (iPhone 7 & iPhone 11)

## Nâng cấp v1.2 (Tốc độ cấp tối đa + Dịch & Lồng tiếng đủ 100% từ giây 00:00)
1. **Quét phụ đề bằng Apple Neural Engine (Vision OCR)**: Quét trực tiếp dải phụ đề Trung phía dưới video offline bằng chip AI iPhone — lấy đủ **100% lời thoại từ `00:00` đến hết video** (không còn bị Apple Speech Cloud giới hạn/cắt đoạn), nhanh gấp **10 lần**! Nếu video không có sub gốc, tự động chuyển sang nhận diện giọng nói đa luồng cắt nhỏ 15 giây.
2. **Dịch gộp đa luồng (nhanh gấp 15 lần)**: Gộp 15–25 câu/lần và chạy 4 luồng song song.
3. **Lồng tiếng AI đa luồng (nhanh gấp 4 lần)**: Chạy song song 4 bộ `AVSpeechSynthesizer` offline cùng lúc.
4. **Làm mờ GPU chỉ trên dải sub (nhanh gấp 9 lần)**: Chỉ chạy Gaussian Blur trên 12% diện tích dải phụ đề phía dưới thay vì toàn màn hình + tìm phụ đề nhị phân `O(log N)` cho video 1–2 tiếng.

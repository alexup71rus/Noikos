import AVFoundation
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import Vision

enum QRCodec {
    private static let context = CIContext()

    static func wifi(name: String, password: String, open: Bool) -> String {
        func escaped(_ value: String) -> String {
            value.map { "\\;,:\"".contains($0) ? "\\" + String($0) : String($0) }.joined()
        }
        let credentials = open ? "" : "P:" + escaped(password) + ";"
        return "WIFI:T:" + (open ? "nopass" : "WPA") + ";S:" + escaped(name) + ";" + credentials + "H:false;;"
    }

    static func contact(name: String, phone: String, email: String) -> String {
        func field(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ";", with: "\\;")
                .replacingOccurrences(of: ",", with: "\\,")
                .components(separatedBy: .newlines).joined(separator: "\\n")
        }
        var lines = ["BEGIN:VCARD", "VERSION:3.0", "N:" + field(name) + ";;;;", "FN:" + field(name)]
        if !phone.isEmpty { lines.append("TEL;TYPE=CELL:" + field(phone)) }
        if !email.isEmpty { lines.append("EMAIL:" + field(email)) }
        lines.append("END:VCARD")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func image(_ text: String) -> UIImage? {
        guard !text.isEmpty, text.utf8.count <= 2000 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let padded = output.extent.insetBy(dx: -4, dy: -4)
        let white = CIImage(color: .white).cropped(to: padded)
        let code = output.composited(over: white).transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        guard let image = context.createCGImage(code, from: code.extent) else { return nil }
        return UIImage(cgImage: image)
    }

    static func read(_ photo: Data) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        if (try? VNImageRequestHandler(data: photo).perform([request])) != nil,
           let results = request.results?.compactMap(\.payloadStringValue), !results.isEmpty {
            return results
        }
        // Vision can fail to create an inference context on some devices.
        if let source = CIImage(data: photo, options: [.applyOrientationProperty: true]),
           let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                     options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) {
            let results = detector.features(in: source).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            if !results.isEmpty { return results }
        }
        throw NoikosError("QR-код не найден. Попробуйте другое фото.")
    }
}

struct QRCard: View {
    private enum ContactField { case phone, email }

    private let photo: Attachment?
    @StateObject private var editing: QRCardEditingState
    private var mode: QRSeed.Kind {
        get { editing.mode }
        nonmutating set { editing.mode = newValue }
    }
    private var fields: [QRSeed.Kind: String] {
        get { editing.fields }
        nonmutating set { editing.fields = newValue }
    }
    @State private var password = ""
    private var open: Bool { editing.open }
    private var phone: String { editing.phone }
    private var email: String { editing.email }
    @State private var showsPhone = false
    @State private var showsEmail = false
    @FocusState private var contactFocus: ContactField?
    @State private var image: UIImage?
    @State private var picked: PhotosPickerItem?
    @State private var camera = false
    @State private var capture: Data?
    @State private var results: [String] = []
    @State private var error: String?
    @State private var reading = false
    @Environment(\.colorScheme) private var scheme

    init(seed: QRSeed, photo: Attachment?, stateKey: ArtifactStateStore.Key? = nil, stateStore: ArtifactStateStore = .shared) {
        self.photo = photo
        _editing = StateObject(wrappedValue: QRCardEditingState(seed: seed, mode: seed.kind, key: stateKey, store: stateStore))
    }

    private var payload: String {
        let input = fields[mode] ?? ""
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        switch mode {
        case .wifi:
            return open || !password.isEmpty ? QRCodec.wifi(name: input, password: password, open: open) : ""
        case .contact:
            return QRCodec.contact(name: value, phone: phone.trimmingCharacters(in: .whitespacesAndNewlines),
                                   email: email.trimmingCharacters(in: .whitespacesAndNewlines))
        case .text: return input
        case .url:
            let url = value.contains("://") ? value : "https://" + value
            guard let components = URLComponents(string: url),
                  ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
                  let host = components.host, !host.isEmpty else { return "" }
            return url
        case .scan: return ""
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("QR-код", systemImage: "qrcode").font(.headline)
                Spacer()
                Button { mode = mode == .scan ? .url : .scan } label: {
                    Label(mode == .scan ? "Создать" : "Распознать",
                          systemImage: mode == .scan ? "plus" : "viewfinder")
                        .font(.subheadline.weight(.medium))
                }
            }
            if mode != .scan {
                Picker("Содержимое", selection: $editing.mode) {
                    Text("Ссылка").tag(QRSeed.Kind.url)
                    Text("Текст").tag(QRSeed.Kind.text)
                    Text("Wi-Fi").tag(QRSeed.Kind.wifi)
                    Text("Контакт").tag(QRSeed.Kind.contact)
                }.pickerStyle(.segmented)
            }
            if mode == .scan { scanner } else { creator }
        }
        .padding(16).frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [Color.indigo.opacity(scheme == .dark ? 0.26 : 0.12), .teal.opacity(0.10)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .buttonStyle(.borderless)
        .textFieldStyle(.roundedBorder)
        .onChange(of: mode) { _, _ in
            showsPhone = false
            showsEmail = false
        }
        .task(id: payload) {
            let text = payload
            image = nil
            guard !text.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let generated = await Task.detached(priority: .userInitiated) { QRCodec.image(text) }.value
            if !Task.isCancelled { image = generated }
        }
        .fullScreenCover(isPresented: $camera) {
            CaptureQR { data in camera = false; if let data { capture = data } }.ignoresSafeArea()
        }
        .task(id: picked) {
            guard let picked else { return }
            await recognize { try await picked.loadTransferable(type: Data.self) }
            self.picked = nil
        }
        .onChange(of: capture) { _, value in
            guard let value else { return }
            capture = nil
            Task { await recognize { value } }
        }
        .task {
            if mode == .scan, let photo { await recognize { await photo.loadJPEG() } }
        }
    }

    private func field(_ kind: QRSeed.Kind) -> Binding<String> {
        Binding(get: { fields[kind] ?? "" }, set: { fields[kind] = $0 })
    }

    private var creator: some View {
        VStack(spacing: 10) {
            Group {
                switch mode {
                case .url:
                    TextField("Адрес сайта", text: field(.url)).keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                case .text:
                    TextField("Введите текст", text: field(.text), axis: .vertical)
                        .lineLimit(1...4)
                case .wifi:
                    TextField("Название сети", text: field(.wifi)).textInputAutocapitalization(.never)
                    HStack {
                        if !open { SecureField("Пароль", text: $password) }
                        Toggle("Без пароля", isOn: $editing.open).font(.caption).fixedSize()
                    }
                case .contact:
                    TextField("Имя", text: field(.contact))
                    contactFields
                case .scan: EmptyView()
                }
            }
            .autocorrectionDisabled()
            if payload.utf8.count > 2000 {
                Text("Слишком много данных для QR-кода. Сократите текст.").font(.footnote)
            } else if let image {
                let code = Image(uiImage: image)
                code.interpolation(.none).resizable().scaledToFit().frame(width: 166, height: 166)
                    .padding(5).background(.white, in: .rect(cornerRadius: 16))
                    .shadow(color: .indigo.opacity(0.12), radius: 8, y: 4)
                    .accessibilityLabel("Готовый QR-код")
                ShareLink(item: code, preview: SharePreview("QR-код", image: code)) {
                    Label("Поделиться", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            } else {
                symbol("qrcode")
                if mode == .url, payload.isEmpty, !(fields[.url] ?? "").isEmpty {
                    Text("Проверьте адрес сайта.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text("Данные из полей остаются на iPhone.").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 1)
    }

    @ViewBuilder private var contactFields: some View {
        let phoneVisible = showsPhone || !phone.isEmpty
        let emailVisible = showsEmail || !email.isEmpty
        if phoneVisible {
            TextField("Телефон", text: $editing.phone)
                .keyboardType(.phonePad).textContentType(.telephoneNumber)
                .focused($contactFocus, equals: .phone)
        }
        if emailVisible {
            TextField("Почта", text: $editing.email)
                .keyboardType(.emailAddress).textContentType(.emailAddress).textInputAutocapitalization(.never)
                .focused($contactFocus, equals: .email)
        }
        if !phoneVisible || !emailVisible {
            HStack(spacing: 14) {
                if !phoneVisible {
                    Button {
                        showsPhone = true
                        contactFocus = .phone
                    } label: {
                        Label("Телефон", systemImage: "plus")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Добавить телефон")
                }
                if !emailVisible {
                    Button {
                        showsEmail = true
                        contactFocus = .email
                    } label: {
                        Label("Почта", systemImage: "plus")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Добавить почту")
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 68, weight: .light))
            .foregroundStyle(LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 128, height: 128)
            .background(.background.opacity(0.6), in: .rect(cornerRadius: 24))
            .padding(.vertical, 12).accessibilityHidden(true)
    }

    private var scanner: some View {
        VStack(spacing: 12) {
            if results.isEmpty {
                symbol("qrcode.viewfinder")
            }
            HStack {
                PhotosPicker(selection: $picked, matching: .images) { Label("Фото", systemImage: "photo") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Камера", systemImage: "camera") {
                        Task {
                            if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
                            else { error = "Разрешите доступ к камере в настройках iPhone." }
                        }
                    }
                }
            }.buttonStyle(.borderedProminent).disabled(reading)
            if let photo {
                Button("Снимок из сообщения") { Task { await recognize { await photo.loadJPEG() } } }.disabled(reading)
            }
            if reading { ProgressView() }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            ForEach(results.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: results[i]).textSelection(.enabled).font(.callout)
                    Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = results[i] }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.background.opacity(0.65), in: .rect(cornerRadius: 13))
            }
            Text("Содержимое видно только вам. Ссылки не открываются автоматически.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func recognize(_ load: () async throws -> Data?) async {
        guard !reading else { return }
        reading = true
        results = []
        error = nil
        defer { reading = false }
        do {
            guard let data = try await load() else { throw NoikosError("Не удалось прочитать фото.") }
            results = try await Task.detached(priority: .userInitiated) { try QRCodec.read(data) }.value
        } catch { self.error = error.localizedDescription }
    }
}

private struct CaptureQR: UIViewControllerRepresentable {
    let finish: (Data?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let owner: CaptureQR
        init(owner: CaptureQR) { self.owner = owner }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { owner.finish(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            owner.finish((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.9))
        }
    }
}

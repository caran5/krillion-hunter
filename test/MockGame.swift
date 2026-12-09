// A stand-in for the Puffer Party screen, for testing Krillion Hunter locally.
// Build: ./test/build-mock.sh   Run: open test/MockGame.app
import SwiftUI

let prompts: [(String, String, [String])] = [
    ("Name a type of bed (for sleeping)", "any answer passes the puffer", ["Futon", "Bunk bed", "Cot"]),
    ("Name a dog breed", "any answer passes the puffer", ["Poodle", "Beagle", "Pug"]),
    ("Name a planet or dwarf planet", "rare answers only pass the puffer", ["Mars", "Earth", "Pluto"]),
]

struct MockView: View {
    @State private var i = 0
    @State private var opp = 0
    @State private var answer = ""
    @State private var chat = ["mik joined", "ceejay joined"]
    @State private var log = ""
    @FocusState private var focused: Bool

    let mono = Font.system(.body, design: .monospaced)

    var body: some View {
        ZStack(alignment: .top) {
            Color(red: 0.11, green: 0.23, blue: 0.36).ignoresSafeArea()
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("TEST CONTROLS").bold()
                    Button("Next prompt") {
                        i = (i + 1) % prompts.count; opp = 0
                        chat = ["new round"]; focused = true
                    }
                    Button("Opponent says an answer") {
                        chat.append("mik: \(prompts[i].2[opp % 3])"); opp += 1; focused = true
                    }
                    Text(log).font(.caption).foregroundStyle(.secondary).frame(width: 180, alignment: .leading)
                }
                .frame(width: 190)

                VStack(spacing: 40) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("C A T E G O R Y  \(i + 1)").foregroundStyle(.pink)
                        Text(prompts[i].0).font(.system(size: 28, weight: .bold, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("▼ \(prompts[i].1) ▼").foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .frame(width: 520, alignment: .leading)
                    .background(Color(red: 0.06, green: 0.11, blue: 0.2))

                    Spacer().frame(height: 120)

                    HStack {
                        TextField("your puffer - type!", text: $answer)
                            .textFieldStyle(.roundedBorder).font(.system(size: 20, design: .monospaced))
                            .frame(width: 380)
                            .focused($focused)
                            .onSubmit(submit)
                        Button("SEND", action: submit)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("CHAT").bold()
                    ForEach(Array(chat.enumerated()), id: \.offset) { _, line in Text("▸ \(line)") }
                    Spacer()
                }
                .padding(12)
                .frame(width: 240, height: 380, alignment: .topLeading)
                .background(Color(red: 0.06, green: 0.11, blue: 0.2))
            }
            .font(mono)
            .foregroundStyle(.white)
            .padding(.top, 30)
        }
        .frame(width: 1100, height: 560)
        .onAppear { focused = true }
    }

    func submit() {
        let v = answer.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        chat.append("ceejay: \(v)")
        log = "submitted \"\(v)\""
        answer = ""; focused = true
    }
}

@main
struct MockGameApp: App {
    var body: some Scene {
        WindowGroup("Mock Puffer Party") { MockView() }.windowResizability(.contentSize)
    }
}

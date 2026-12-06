import Foundation

/// Motore Cloud ufficiale BroadLink Magic Home (basato su `ibroadlink/ha_magic_home`).
/// Permette di lasciare la lampadina configurata su Magic Home (così Alexa funziona 24/7)
/// e controllarla contemporaneamente da Domus (anche fuori casa su 4G/5G) tramite il
/// Codice di autorizzazione copiato da Magic Home -> Io -> Servizi di terze parti.
actor ProtocolloMagicHomeCloud {
    static let condiviso = ProtocolloMagicHomeCloud()

    private let baseURL = "https://ha-magic-home-mfdddeskcg.cn-hangzhou.fcapp.run"
    private let redirectURI = "http://homeassistant.local:8123"
    private let sessione: URLSession

    enum ErroreMagicHomeCloud: LocalizedError {
        case codiceNonValido
        case rispostaNonValida(String)
        case nonAutenticato

        var errorDescription: String? {
            switch self {
            case .codiceNonValido:
                return "Inserisci il codice di autorizzazione copiato da Magic Home."
            case .rispostaNonValida(let msg):
                return msg
            case .nonAutenticato:
                return "Sessione Magic Home scaduta: incolla un nuovo codice di autorizzazione nelle Impostazioni."
            }
        }
    }

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 18
        self.sessione = URLSession(configuration: cfg)
    }

    // MARK: - Autenticazione OAuth2 con codice Magic Home

    func autorizza(codice: String, regione: RegioneMagicHome) async throws -> CredenzialiMagicHome {
        let pulito = codice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pulito.isEmpty else { throw ErroreMagicHomeCloud.codiceNonValido }

        let encoded = pulito.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pulito
        let urlStr = "\(baseURL)/oauth/v2/token?grant_type=authorization_code&code=\(encoded)&client_id=&redirect_uri=\(redirectURI)"
        guard let url = URL(string: urlStr) else {
            throw ErroreMagicHomeCloud.rispostaNonValida("URL di autorizzazione non valido")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(regione.rawValue, forHTTPHeaderField: "CLOUD_SERVERS_DOMAIN")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["auth_code": pulito])

        let (dati, resp) = try await sessione.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw ErroreMagicHomeCloud.rispostaNonValida("Errore HTTP \(code) durante l'autorizzazione Magic Home")
        }
        guard let json = try? JSONSerialization.jsonObject(with: dati) as? [String: Any] else {
            throw ErroreMagicHomeCloud.rispostaNonValida("Risposta Magic Home non leggibile")
        }
        let expiresIn = (json["expires_in"] as? Int) ?? Int(json["expires_in"] as? String ?? "0") ?? 0
        guard expiresIn > 0, let access = json["access_token"] as? String, !access.isEmpty else {
            let status = json["status"] ?? "sconosciuto"
            throw ErroreMagicHomeCloud.rispostaNonValida("Codice di autorizzazione non valido o scaduto (stato \(status))")
        }
        let refresh = (json["refresh_token"] as? String) ?? ""
        let nuove = CredenzialiMagicHome(
            regione: regione,
            accessToken: access,
            refreshToken: refresh,
            scadenzaToken: Date().addingTimeInterval(TimeInterval(max(60, expiresIn - 120)))
        )
        ArchivioCondiviso.salvaCredenzialiMagicHome(nuove)
        return nuove
    }

    func rinnovaToken(credenziali: CredenzialiMagicHome) async throws -> CredenzialiMagicHome {
        let refresh = credenziali.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refresh.isEmpty else { throw ErroreMagicHomeCloud.nonAutenticato }

        let encoded = refresh.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? refresh
        let urlStr = "\(baseURL)/oauth/v2/token?grant_type=refresh_token&refresh_token=\(encoded)"
        guard let url = URL(string: urlStr) else {
            throw ErroreMagicHomeCloud.rispostaNonValida("URL di rinnovo token non valido")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(credenziali.regione.rawValue, forHTTPHeaderField: "CLOUD_SERVERS_DOMAIN")

        let (dati, resp) = try await sessione.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: dati) as? [String: Any] else {
            throw ErroreMagicHomeCloud.nonAutenticato
        }
        let expiresIn = (json["expires_in"] as? Int) ?? Int(json["expires_in"] as? String ?? "0") ?? 0
        guard expiresIn > 0, let access = json["access_token"] as? String, !access.isEmpty else {
            throw ErroreMagicHomeCloud.nonAutenticato
        }
        let nuovoRefresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? refresh
        let aggiornate = CredenzialiMagicHome(
            regione: credenziali.regione,
            accessToken: access,
            refreshToken: nuovoRefresh,
            scadenzaToken: Date().addingTimeInterval(TimeInterval(max(60, expiresIn - 120)))
        )
        ArchivioCondiviso.salvaCredenzialiMagicHome(aggiornate)
        return aggiornate
    }

    private func credenzialiValide(_ base: CredenzialiMagicHome, forzaRinnovo: Bool = false) async throws -> CredenzialiMagicHome {
        let correnti = ArchivioCondiviso.caricaCredenzialiMagicHome()
        let attive = correnti.configurate ? correnti : base
        guard attive.configurate else { throw ErroreMagicHomeCloud.nonAutenticato }
        if !forzaRinnovo && !attive.accessToken.isEmpty && attive.scadenzaToken > Date() {
            return attive
        }
        return try await rinnovaToken(credenziali: attive)
    }

    // MARK: - Scoperta dispositivi dal Cloud Magic Home

    func importaLuci(credenziali: CredenzialiMagicHome) async throws -> [Luce] {
        var attive = try await credenzialiValide(credenziali)
        var risposta = try await eseguiDiscovery(credenziali: attive)
        if risposta == nil, !attive.refreshToken.isEmpty {
            attive = try await credenzialiValide(attive, forzaRinnovo: true)
            risposta = try await eseguiDiscovery(credenziali: attive)
        }
        guard let endpoints = risposta else {
            throw ErroreMagicHomeCloud.rispostaNonValida("Impossibile leggere i dispositivi da Magic Home Cloud")
        }

        var risultato: [Luce] = []
        for ep in endpoints {
            guard let endpointId = ep["endpointId"] as? String, !endpointId.isEmpty else { continue }
            let categorie = (ep["displayCategories"] as? [String] ?? []).map { $0.uppercased() }
            let capDict = estraiCapacita(ep["capabilities"] as? [[String: Any]] ?? [])

            let eLuce = categorie.contains("LIGHT") ||
                capDict["SetBrightness"] != nil ||
                capDict["SetColor"] != nil ||
                capDict["SetColorTemp"] != nil
            guard eLuce else { continue }

            let nome = (ep["friendlyName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let stanza = (ep["roomName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reachable = (ep["isReachable"] as? Bool) ?? true

            let cookieObj = ep["cookie"] as? [String: Any] ?? [:]
            let cookieJSON: String?
            if let d = try? JSONSerialization.data(withJSONObject: cookieObj),
               let s = String(data: d, encoding: .utf8) {
                cookieJSON = s
            } else {
                cookieJSON = nil
            }

            // Estrae il MAC dagli ultimi 12 caratteri hex di `cookie.did` (es. 00000000000000000000a043b0476472 -> A043B0476472)
            var macEstratto: String? = nil
            if let did = cookieObj["did"] as? String, did.count >= 12 {
                let tail = String(did.suffix(12)).uppercased()
                if tail.allSatisfy({ $0.isHexDigit }) {
                    macEstratto = tail
                }
            }

            let idUnivoco = macEstratto.map { "mh-bl-\($0.lowercased())" } ?? "mh-cloud-\(endpointId)"
            let nomeFinale = (nome?.isEmpty == false) ? nome! : "Lampadina Magic Home"
            let tipo: TipoLuce = nomeFinale.lowercased().contains("strip") || nomeFinale.lowercased().contains("striscia") ? .striscia : .lampadina

            let luce = Luce(
                id: idUnivoco,
                nome: nomeFinale,
                stanza: (stanza?.isEmpty == false) ? stanza! : "Casa",
                marca: .magicHome,
                tipo: tipo,
                accensione: reachable,
                porta: 80,
                mac: macEstratto,
                varianteMagic: .broadlink,
                magicCloudEndpointId: endpointId,
                magicCloudCookieJSON: cookieJSON,
                magicCloudCapacita: capDict.isEmpty ? nil : capDict,
                online: reachable,
                viaLocale: false,
                preferitaWidget: true
            )
            risultato.append(luce)
        }
        return risultato
    }

    private func eseguiDiscovery(credenziali: CredenzialiMagicHome) async throws -> [[String: Any]]? {
        guard let url = URL(string: "\(baseURL)/dnaproxy/v2/discover?license=") else { return nil }
        let body: [String: Any] = [
            "directive": [
                "header": [
                    "namespace": "DNA.Discovery",
                    "name": "Discover",
                    "interfaceVersion": "2",
                    "messageId": UUID().uuidString.lowercased()
                ],
                "payload": [
                    "scope": [
                        "type": "BearerToken",
                        "token": credenziali.accessToken
                    ]
                ]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(credenziali.regione.rawValue, forHTTPHeaderField: "CLOUD_SERVERS_DOMAIN")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (dati, resp) = try await sessione.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: dati) as? [String: Any],
              let event = root["event"] as? [String: Any] else {
            return nil
        }
        if let payload = event["payload"] as? [String: Any],
           let status = payload["status"] as? Int, status != 0 {
            return nil
        }
        return event["endpoints"] as? [[String: Any]] ?? []
    }

    private func estraiCapacita(_ lista: [[String: Any]]) -> [String: CapacitaMagicHomeCloud] {
        var mappa: [String: CapacitaMagicHomeCloud] = [:]
        for cap in lista {
            guard let iface = cap["interface"] as? String else { continue }
            let actions = ((cap["actions"] as? [String: Any])?["supported"] as? [[String: Any]]) ?? []
            let props = ((cap["properties"] as? [String: Any])?["supported"] as? [[String: Any]]) ?? []
            for (idx, act) in actions.enumerated() {
                guard let actName = act["name"] as? String else { continue }
                let propName: String
                if idx < props.count, let p = props[idx]["name"] as? String {
                    propName = p
                } else if let p = props.first?["name"] as? String {
                    propName = p
                } else {
                    propName = ""
                }
                mappa[actName] = CapacitaMagicHomeCloud(interface: iface, proprieta: propName)
            }
        }
        return mappa
    }

    // MARK: - Invio comandi Cloud

    func inviaStato(_ luce: Luce, credenziali: CredenzialiMagicHome) async -> Bool {
        guard let endpointId = luce.magicCloudEndpointId, !endpointId.isEmpty else { return false }
        guard var attive = try? await credenzialiValide(credenziali) else { return false }

        let cookie: [String: Any]
        if let jsonStr = luce.magicCloudCookieJSON,
           let d = jsonStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            cookie = parsed
        } else {
            cookie = [:]
        }

        let caps = luce.magicCloudCapacita ?? [:]

        // 1. Accensione / Spegnimento
        let capPower = caps["ChangePowerState"] ?? CapacitaMagicHomeCloud(interface: "DNA.PowerController", proprieta: "powerState")
        let payloadPower: [String: Any] = capPower.proprieta.isEmpty
            ? ["powerState": luce.accensione ? "ON" : "OFF"]
            : [capPower.proprieta: luce.accensione ? "ON" : "OFF"]

        var okPower = await inviaDirettiva(
            credenziali: attive,
            endpointId: endpointId,
            cookie: cookie,
            namespace: capPower.interface,
            action: "ChangePowerState",
            payload: payloadPower
        )

        if !okPower, !attive.refreshToken.isEmpty,
           let rinnovate = try? await credenzialiValide(attive, forzaRinnovo: true) {
            attive = rinnovate
            okPower = await inviaDirettiva(
                credenziali: attive,
                endpointId: endpointId,
                cookie: cookie,
                namespace: capPower.interface,
                action: "ChangePowerState",
                payload: payloadPower
            )
        }

        guard okPower else { return false }
        guard luce.accensione else { return true }

        // 2. Luminosità (1...100)
        if let capBri = caps["SetBrightness"] {
            let valBri = max(1, min(100, Int((luce.luminosita * 100.0).rounded())))
            let prop = capBri.proprieta.isEmpty ? "brightness" : capBri.proprieta
            _ = await inviaDirettiva(
                credenziali: attive,
                endpointId: endpointId,
                cookie: cookie,
                namespace: capBri.interface,
                action: "SetBrightness",
                payload: [prop: valBri]
            )
        }

        // 3. Bianco (SetColorTemp 0...100) oppure Colore RGB puro (SetColor)
        switch luce.modo {
        case .bianco:
            if let capCT = caps["SetColorTemp"] {
                let valCT = max(0, min(100, Int(ceil(Double(luce.kelvin - 2700) / Double(6500 - 2700) * 100.0))))
                let prop = capCT.proprieta.isEmpty ? "colortemp" : capCT.proprieta
                _ = await inviaDirettiva(
                    credenziali: attive,
                    endpointId: endpointId,
                    cookie: cookie,
                    namespace: capCT.interface,
                    action: "SetColorTemp",
                    payload: [prop: valCT]
                )
            }
        case .colore, .effetto:
            if let capCol = caps["SetColor"] {
                let c = luce.rgbPuro
                _ = await inviaDirettiva(
                    credenziali: attive,
                    endpointId: endpointId,
                    cookie: cookie,
                    namespace: capCol.interface,
                    action: "SetColor",
                    payload: [
                        "red": Int(c.r),
                        "green": Int(c.g),
                        "blue": Int(c.b)
                    ]
                )
            }
        }

        return true
    }

    private func inviaDirettiva(
        credenziali: CredenzialiMagicHome,
        endpointId: String,
        cookie: [String: Any],
        namespace: String,
        action: String,
        payload: [String: Any]
    ) async -> Bool {
        guard let url = URL(string: "\(baseURL)/dnaproxy/v2/control?license=") else { return false }
        let body: [String: Any] = [
            "directive": [
                "header": [
                    "namespace": namespace,
                    "name": action,
                    "interfaceVersion": "2",
                    "messageId": UUID().uuidString.lowercased()
                ],
                "endpoint": [
                    "scope": [
                        "type": "BearerToken",
                        "token": credenziali.accessToken
                    ],
                    "endpointId": endpointId,
                    "cookie": cookie
                ],
                "payload": payload
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(credenziali.regione.rawValue, forHTTPHeaderField: "CLOUD_SERVERS_DOMAIN")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (dati, resp) = try? await sessione.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: dati) as? [String: Any],
              let event = root["event"] as? [String: Any],
              let resPayload = event["payload"] as? [String: Any],
              let status = resPayload["status"] as? Int else {
            return false
        }
        return status == 0
    }
}

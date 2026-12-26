import PhotoMasterLocalization
import Foundation

/// Input terminology only. Unknown system languages deliberately use English.
struct OrganizationInputLanguage: Equatable {
    let code: String
    static var current: Self { .init(preferredLanguages: Locale.preferredLanguages) }

    init(preferredLanguages: [String]) {
        code = AppL10n.resolve(preferredLanguages:preferredLanguages)
    }

    enum Term: Int, CaseIterable {
        case reference, comparison, compare, withinReference, prepare, selectReference, photoFolder, photoLibrary, inputHint
    }
    subscript(_ term: Term) -> String {
        if let values=Self.translations[code], values.indices.contains(term.rawValue), !values[term.rawValue].isEmpty {
            return values[term.rawValue]
        }
        return Self.translations["en"]![term.rawValue]
    }

    private static let translations: [String: [String]] = [
        "en": ["Reference photos", "Photos to compare", "Compare photos", "Find duplicates in reference photos", "Check library access first", "Choose the reference photo folder.", "Photo folder", "Photos library", "Choose the photos, then start the comparison."],
        "ko": ["기준 사진", "비교할 사진", "사진 비교하기", "기준 사진 안에서 중복 찾기", "먼저 보관함 접근 확인", "기준 사진 폴더를 선택하세요.", "일반 사진 폴더", "사진 앱 보관함", "사진 위치를 확인한 뒤 검사를 시작하세요."],
        "ja": ["基準にする写真", "比較する写真", "写真を比較", "基準にする写真内の重複を検索", "まずライブラリへのアクセスを確認", "基準にする写真のフォルダを選択してください。", "写真フォルダ", "写真ライブラリ", "写真の場所を確認してから検索を開始してください。"],
        "zh-Hans": ["基准照片", "待比较照片", "比较照片", "查找基准照片中的重复项", "先检查照片图库访问权限", "请选择基准照片文件夹。", "照片文件夹", "照片图库", "确认照片位置后开始检查。"],
        "zh-Hant": ["基準照片", "待比較照片", "比較照片", "尋找基準照片中的重複項目", "先檢查照片圖庫取用權限", "請選擇基準照片資料夾。", "照片資料夾", "照片圖庫", "確認照片位置後開始檢查。"],
        "es": ["Fotos de referencia", "Fotos para comparar", "Comparar fotos", "Buscar duplicados en las fotos de referencia", "Comprobar primero el acceso a la fototeca", "Selecciona la carpeta de fotos de referencia.", "Carpeta de fotos", "Fototeca", "Comprueba la ubicación de las fotos antes de empezar."],
        "fr": ["Photos de référence", "Photos à comparer", "Comparer les photos", "Rechercher les doublons dans les photos de référence", "Vérifier d’abord l’accès à la photothèque", "Sélectionnez le dossier des photos de référence.", "Dossier de photos", "Photothèque", "Vérifiez l’emplacement des photos avant de commencer."],
        "de": ["Referenzfotos", "Zu vergleichende Fotos", "Fotos vergleichen", "Duplikate in den Referenzfotos suchen", "Zuerst Zugriff auf die Mediathek prüfen", "Wähle den Ordner mit den Referenzfotos aus.", "Fotoordner", "Fotomediathek", "Prüfe die Fotoordner, bevor du die Suche startest."],
        "pt": ["Fotos de referência", "Fotos para comparar", "Comparar fotos", "Procurar duplicados nas fotos de referência", "Verificar primeiro o acesso à fototeca", "Selecione a pasta de fotos de referência.", "Pasta de fotos", "Fototeca", "Verifique a localização das fotos antes de começar."],
        "it": ["Foto di riferimento", "Foto da confrontare", "Confronta foto", "Trova duplicati nelle foto di riferimento", "Verifica prima l’accesso alla libreria", "Seleziona la cartella delle foto di riferimento.", "Cartella di foto", "Libreria foto", "Verifica la posizione delle foto prima di iniziare."]
    ]
}

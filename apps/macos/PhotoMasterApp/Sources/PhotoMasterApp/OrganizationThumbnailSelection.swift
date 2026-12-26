import Foundation

enum OrganizationThumbnailSelection {
    /// Keep the actual keeper visible even on later pages of large groups.
    static func pair(in group:OrganizationGroup,keeperID:String,page:Int,matching:[OrganizationFile]?=nil) -> [OrganizationFile] {
        let keeper=group.files.first{$0.id == keeperID} ?? group.keeper
        let matches=matching ?? group.files
        let visible=matches.dropFirst(max(0,page)*50).prefix(50)
        guard let other=visible.first(where:{$0.id != keeper.id}) ?? matches.first(where:{$0.id != keeper.id}) else { return [keeper] }
        return [keeper,other]
    }
}

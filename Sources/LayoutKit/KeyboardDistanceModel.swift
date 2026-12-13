import Foundation

public struct KeyboardDistanceModel: CharacterDistanceProviding, Sendable {
    public let layout: KeyboardLayoutID
    public let costs: KeyboardDistanceCosts
    public let mapper: LayoutMapper
    private let rowStaggers: [Double]

    public init(
        layout: KeyboardLayoutID,
        costs: KeyboardDistanceCosts = .init(),
        mapper: LayoutMapper = .init()
    ) {
        self.layout = layout
        self.costs = costs
        self.mapper = mapper
        self.rowStaggers = mapper.rowStaggers(for: layout)
    }

    public func distance(from a: Unicode.Scalar, to b: Unicode.Scalar) -> Double {
        if a == b {
            return 0.0
        }
        guard let posA = mapper.keyPosition(for: a, in: layout),
              let posB = mapper.keyPosition(for: b, in: layout) else {
            return costs.substitution
        }
        if posA.row == posB.row && posA.column == posB.column {
            return posA.isShifted != posB.isShifted ? costs.shifted : 0.0
        }

        let shiftPenalty = (posA.isShifted == posB.isShifted) ? 0.0 : costs.shifted

        if posA.row == posB.row && abs(posA.column - posB.column) == 1 {
            return min(costs.substitution, costs.adjacentColumn + shiftPenalty)
        }

        if abs(posA.row - posB.row) == 1 {
            let staggerA = posA.row < rowStaggers.count ? rowStaggers[posA.row] : 0.0
            let staggerB = posB.row < rowStaggers.count ? rowStaggers[posB.row] : 0.0
            let xA = Double(posA.column) + staggerA
            let xB = Double(posB.column) + staggerB
            if abs(xA - xB) <= 1.0 {
                return min(costs.substitution, costs.adjacentRow + shiftPenalty)
            }
        }

        return costs.substitution
    }
}

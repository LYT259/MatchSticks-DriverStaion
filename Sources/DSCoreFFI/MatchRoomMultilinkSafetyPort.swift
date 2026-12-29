import Foundation
import DSCore

public final class MatchRoomMultilinkSafetyPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
    private enum Target {
        case host(MatchRoomMultilinkHostAdapter)
        case member(MatchRoomMultilinkMemberAdapter)
    }

    private let target: Target

    public init(host: MatchRoomMultilinkHostAdapter) {
        target = .host(host)
    }

    public init(member: MatchRoomMultilinkMemberAdapter) {
        target = .member(member)
    }

    public func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        switch (target, outbound) {
        case (.member(let member), .sendToHost(let incident)):
            _ = member.sendEmergency(incident.msrmV2Incident)
        case (.host(let host), .relayToMembers(let incident, _)):
            if !host.containsIncident(incident.msrmV2Incident) {
                _ = host.sendEmergency(incident.msrmV2Incident)
            }
        case (.host(let host), .replayToMember(let incident, let memberID)):
            if host.containsIncident(incident.msrmV2Incident) {
                _ = host.replayIncidents(to: memberID)
            } else {
                _ = host.sendEmergency(incident.msrmV2Incident, to: memberID)
            }
        default:
            break
        }
    }
}

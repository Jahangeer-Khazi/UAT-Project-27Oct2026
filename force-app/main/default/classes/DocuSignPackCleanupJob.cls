/**
 * @description  Deletes ONE downloaded DocuSign loan pack file from the Case Files, CLEANUP_DELAY_MINUTES minutes
 *               after DocuSignPackDownloadJob created it (the LWC has downloaded it to the user's computer by then).
 *               Safety: the file is deleted only when ALL of these are true, otherwise nothing is deleted:
 *                 1. it is the exact ContentDocument Id passed in (no search by name, no bulk delete);
 *                 2. its title starts with DocuSignPackDownloadJob.FILE_TITLE_PREFIX ("Downloaded Complete Loan Pdf - ");
 *                 3. it is a PDF;
 *                 4. it is attached to the Case it was downloaded for, and only to that Case (and users' libraries); if someone
 *                    has also attached it to another record (another Case, Content__c, ...), it is kept.
 *               Other files on the Case (signed documents, Manager's Cheques, CertificateOfCompletion,
 *               other loan packs) are never touched.
 *               The deleted file goes to the Recycle Bin (restorable for 15 days).
 */
public without sharing class DocuSignPackCleanupJob implements Queueable {

    public static final String ERROR_ACTION_PREFIX = 'DocuSign Pack Cleanup ';

    private final Id contentDocumentId;
    private final Id caseId;

    public DocuSignPackCleanupJob(Id contentDocumentId, Id caseId) {
        this.contentDocumentId = contentDocumentId;
        this.caseId = caseId;
    }

    public void execute(QueueableContext context) {
        try {
            if (isDownloadedPack(contentDocumentId, caseId)) {
                delete new ContentDocument(Id = contentDocumentId);
            }
        } catch (Exception e) {
            logError(context.getJobId(), e.getMessage());
        }
    }

    /**
     * @description  True only when the file is a downloaded loan pack that is safe to delete (see class header).
     **/
    @TestVisible
    private static Boolean isDownloadedPack(Id docId, Id caseId) {
        if (docId == null || caseId == null) {
            return false;
        }
        String titleFilter = DocuSignPackDownloadJob.FILE_TITLE_PREFIX + '%';
        List<ContentDocument> docs = [
            SELECT Id
            FROM ContentDocument
            WHERE Id = :docId
              AND Title LIKE :titleFilter
              AND FileExtension = 'pdf'
            LIMIT 1
        ];
        if (docs.isEmpty()) {
            return false; // already deleted, renamed, or not a loan pack: leave it alone
        }
        Boolean linkedToCase = false;
        for (ContentDocumentLink link : [SELECT LinkedEntityId FROM ContentDocumentLink WHERE ContentDocumentId = :docId]) {
            if (link.LinkedEntityId == caseId) {
                linkedToCase = true;
            } else if (link.LinkedEntityId.getSObjectType() != User.SObjectType) {
                return false; // also attached to another record: keep it
            }
        }
        return linkedToCase; // not on this Case: leave it alone
    }

    private void logError(Id jobId, String message) {
        List<Case> cases = [SELECT Id, Customer_CIF__c, AccountId, Type FROM Case WHERE Id = :caseId LIMIT 1];
        if (cases.isEmpty()) {
            return;
        }
        Case c = cases[0];
        insert SM001_ApiCalls.setSystemAction(
            'contentDocumentId: ' + contentDocumentId,
            message,
            null, 'DELETE',
            c.Id, c.Customer_CIF__c, c.AccountId,
            null,
            ERROR_ACTION_PREFIX + jobId,
            c.Type
        );
    }
}

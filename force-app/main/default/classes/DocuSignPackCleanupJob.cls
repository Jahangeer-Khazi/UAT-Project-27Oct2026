/**
 * @description  Deletes ONE temporary DocuSign file after a delay:
 *                 - a loan pack saved to the Case Files by DocuSignPackDownloadJob ("Download"), or
 *                 - a single document saved to the user's private library by DocuSignDocumentViewerController
 *                   ("View Documents"; created with caseId = null).
 *               Safety: the file is deleted only when ALL of these are true, otherwise nothing is deleted:
 *                 1. it is the exact ContentDocument Id passed in (no search by name, no bulk delete);
 *                 2. its title starts with DocuSignPackDownloadJob.FILE_TITLE_PREFIX ("Downloaded Complete Loan Pdf - ")
 *                    or DocuSignDocumentViewerController.FILE_TITLE_PREFIX ("Loan Pack Document - ");
 *                 3. it is a PDF;
 *                 4. with a caseId: it is attached to that Case, and only to that Case (and users' libraries);
 *                    without a caseId: it is attached to no record at all (users' libraries only).
 *                    If someone has attached it to another record (another Case, Content__c, ...), it is kept.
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
        if (docId == null) {
            return false;
        }
        List<String> titleFilters = new List<String>{
            DocuSignPackDownloadJob.FILE_TITLE_PREFIX + '%',
            DocuSignDocumentViewerController.FILE_TITLE_PREFIX + '%'
        };
        List<ContentDocument> docs = [
            SELECT Id
            FROM ContentDocument
            WHERE Id = :docId
              AND Title LIKE :titleFilters
              AND FileExtension = 'pdf'
            LIMIT 1
        ];
        if (docs.isEmpty()) {
            return false; // already deleted, renamed, or not a loan pack: leave it alone
        }
        Boolean linkedToCase = false;
        for (ContentDocumentLink link : [SELECT LinkedEntityId FROM ContentDocumentLink WHERE ContentDocumentId = :docId]) {
            if (caseId != null && link.LinkedEntityId == caseId) {
                linkedToCase = true;
            } else if (link.LinkedEntityId.getSObjectType() != User.SObjectType) {
                return false; // attached to a(nother) record: keep it
            }
        }
        // With a Case: it must be on that Case. Without a Case: users' libraries only (checked above).
        return caseId == null ? true : linkedToCase;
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
